# frozen_string_literal: true

class Clover
  hash_branch(:project_location_prefix, "load-balancer") do |r|
    r.get api? do
      load_balancer_list
    end

    r.on LOAD_BALANCER_NAME_OR_UBID do |lb_name, lb_id|
      if lb_name
        r.post api? do
          check_visible_location
          load_balancer_post(lb_name)
        end

        filter = {Sequel[:load_balancer][:name] => lb_name}
      else
        filter = {Sequel[:load_balancer][:id] => lb_id}
      end

      filter[:private_subnet_id] = @project.private_subnets_dataset.where(location_id: @location.id).select(Sequel[:private_subnet][:id])
      @lb = lb = @project.load_balancers_dataset.first(filter)

      check_found_object(lb)

      r.post %w[attach-vm detach-vm].freeze do |action|
        authorize("LoadBalancer:edit", lb)
        handle_validation_failure("networking/load_balancer/show") { @page = "vms" }

        unless (vm = authorized_vm(location_id: lb.private_subnet.location_id))
          fail Validation::ValidationFailed.new("vm_id" => "No matching VM found in #{lb.display_location}")
        end

        actioned = nil

        DB.transaction do
          if action == "attach-vm"
            if vm.load_balancer
              fail Validation::ValidationFailed.new("vm_id" => "VM is already attached to a load balancer")
            end

            if lb.ipv4_enabled?
              fail Validation::ValidationFailed.new("vm_id" => "You cannot attach a VM to a load balancer with IPv4 enabled if the VM does not have IPv4 enabled") unless vm.ip4_enabled
            end

            begin
              lb.add_vm(vm)
            rescue Sequel::UniqueConstraintViolation
              # A concurrent request attached the VM after the check above.
              fail Validation::ValidationFailed.new("vm_id" => "VM is already attached to a load balancer")
            end
            audit_log(lb, "attach_vm", vm)
            actioned = "attached to"
          else
            lb.detach_vm(vm)
            audit_log(lb, "detach_vm", vm)
            actioned = "detached from"
          end
        end

        if api?
          Serializers::LoadBalancer.serialize(lb, {detailed: true})
        else
          flash["notice"] = "VM is #{actioned} the load balancer"
          r.redirect lb, "/vms"
        end
      end

      r.get true do
        authorize("LoadBalancer:view", lb)
        if api?
          Serializers::LoadBalancer.serialize(lb, {detailed: true})
        else
          r.redirect lb, "/overview"
        end
      end

      r.delete true do
        authorize("LoadBalancer:delete", lb)
        DB.transaction do
          lb.incr_destroy
          audit_log(lb, "destroy")
        end

        if web?
          flash["notice"] = "Load balancer scheduled for deletion."
          r.redirect @project, "/load-balancer"
        else
          204
        end
      end

      r.patch api? do
        authorize("LoadBalancer:edit", lb)
        algorithm, health_check_endpoint = typecast_params.nonempty_str!(%w[algorithm health_check_endpoint].freeze)
        Validation.validate_load_balancer_health_check_endpoint(health_check_endpoint)
        src_port, dst_port = typecast_params.pos_int!(%w[src_port dst_port].freeze)
        vm_ids = typecast_params.array(:ubid_uuid, "vms")
        cert_enabled = typecast_params.bool("cert_enabled")
        cert_enablement_changed = !cert_enabled.nil? && lb.cert_enabled != cert_enabled

        DB.transaction do
          lb.update(algorithm:, health_check_endpoint:)
          lb.ports_dataset.update(src_port: Validation.validate_port(:src_port, src_port), dst_port: Validation.validate_port(:dst_port, dst_port))

          new_vms = dataset_authorize(@project.vms_dataset, "Vm:view").eager(:load_balancer).where(id: vm_ids).all

          unless vm_ids.length == new_vms.length
            fail Validation::ValidationFailed.new("vms" => "VM not found")
          end

          attached_vms, vms_to_attach = new_vms.partition(&:load_balancer)
          if attached_vms.any? { it.load_balancer.id != lb.id }
            fail Validation::ValidationFailed.new("vms" => "VM is already attached to a load balancer")
          end
          begin
            lb.add_vms(vms_to_attach) unless vms_to_attach.empty?
          rescue Sequel::UniqueConstraintViolation => e
            # A concurrent request attached the VM after the check above.
            vm = vms_to_attach.find { e.message.include?(it.id) }
            fail Validation::ValidationFailed.new("vms" => "VM #{vm.ubid} is already attached to a load balancer")
          end

          unless (removed_vms = lb.vms.reject { vm_ids.include?(it.id) }).empty?
            lb.evacuate_vms(removed_vms)
            lb.remove_vms(removed_vms)
          end

          lb.incr_update_load_balancer
          if cert_enablement_changed
            cert_enabled ? lb.enable_cert_server : lb.disable_cert_server
          end
          audit_log(lb, "update")
        end
        Serializers::LoadBalancer.serialize(lb.reload, {detailed: true})
      end

      r.rename lb, perm: "LoadBalancer:edit", serializer: Serializers::LoadBalancer, serializer_options: {detailed: true}, template_prefix: "networking/load_balancer" do
        lb.incr_rewrite_dns_records
        lb.incr_refresh_cert if lb.hostname_version == 1 && lb.cert_enabled
      end

      r.post "toggle-ssl-certificate" do
        authorize("LoadBalancer:edit", lb)
        cert_enabled = typecast_params.bool("cert_enabled")

        # check if certificates are getting enabled or they were already enabled
        if lb.cert_enabled != cert_enabled
          DB.transaction do
            if cert_enabled
              lb.enable_cert_server
              lb.incr_refresh_cert
              audit_log(lb, "enable_ssl")
            else
              lb.disable_cert_server
              audit_log(lb, "disable_ssl")
            end
          end
        else
          no_audit_log
        end

        if api?
          Serializers::LoadBalancer.serialize(lb, {detailed: true})
        else
          flash["notice"] = "SSL certificates #{cert_enabled ? "enabled" : "disabled"}"
          r.redirect lb, "/settings"
        end
      end

      r.show_object(lb, actions: %w[overview vms settings].freeze, perm: "LoadBalancer:view", template: "networking/load_balancer/show")
    end
  end
end
