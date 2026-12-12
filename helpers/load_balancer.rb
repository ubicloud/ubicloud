# frozen_string_literal: true

class Clover
  def load_balancer_list
    dataset = dataset_authorize(@project.load_balancers_dataset, "LoadBalancer:view").eager(private_subnet: :location)
    dataset = dataset.join(:private_subnet, id: Sequel[:load_balancer][:private_subnet_id]).where(location_id: @location.id).select_all(:load_balancer) if @location
    if api?
      paginated_result(dataset.eager(:ports), Serializers::LoadBalancer)
    else
      @lbs = dataset.all
      view "networking/load_balancer/index"
    end
  end

  def load_balancer_post(name)
    authorize("LoadBalancer:create", @project)

    algorithm, health_check_protocol = typecast_params.nonempty_str!(%w[algorithm health_check_protocol].freeze)
    stack = typecast_params.nonempty_str("stack") || "dual"
    src_port, dst_port = typecast_params.pos_int!(%w[src_port dst_port].freeze)
    cert_enabled_param = typecast_params.bool("cert_enabled")
    cert_enabled = cert_enabled_param.nil? ? health_check_protocol == "https" : cert_enabled_param
    health_check_endpoint = typecast_params.nonempty_str("health_check_endpoint") || Prog::Vnet::LoadBalancerNexus::DEFAULT_HEALTH_CHECK_ENDPOINT

    unless (ps = authorized_private_subnet(location_id: @location&.id))
      fail Validation::ValidationFailed.new("private_subnet_id" => "Private subnet not found")
    end

    unless ps.location.visible_or_for_project?(@project.id, @project.visible_location_names)
      fail Validation::ValidationFailed.new("private_subnet_id" => "Private subnet is in location \"#{ps.display_location}\", which does not accept new resources")
    end

    if load_balancer_name_taken?(name, ps.location_id)
      fail Validation::ValidationFailed.new("name" => "Load balancer with this name already exists in this location")
    end

    lb = nil
    DB.transaction do
      lb = Prog::Vnet::LoadBalancerNexus.assemble(
        ps.id,
        name:,
        algorithm:,
        stack: Validation.validate_load_balancer_stack(stack),
        src_port: Validation.validate_port(:src_port, src_port),
        dst_port: Validation.validate_port(:dst_port, dst_port),
        health_check_endpoint:,
        health_check_protocol:,
        cert_enabled:,
      ).subject
      audit_log(lb, "create")
    end

    if api?
      Serializers::LoadBalancer.serialize(lb, {detailed: true})
    else
      flash["notice"] = "'#{name}' is created"
      request.redirect lb
    end
  end

  # The unique index is on private_subnet_id and name, but the routes
  # look up a load balancer by name within a location.
  def load_balancer_name_taken?(name, location_id)
    !@project.load_balancers_dataset
      .where(name:, private_subnet_id: @project.private_subnets_dataset.where(location_id:).select(:id))
      .empty?
  end

  def generate_load_balancer_options
    options = OptionTreeGenerator.new
    options.add_option(name: "name")
    options.add_option(name: "description")
    open_location_ids = Location.visible_or_for_project(@project.id, @project.visible_location_names).select(:id)
    options.add_option(name: "private_subnet_id", values: dataset_authorize(@project.private_subnets_dataset.where(location_id: open_location_ids), "PrivateSubnet:view").map { {value: it.ubid, display_name: it.name} })
    options.add_option(name: "algorithm", values: ["Round Robin", "Hash Based"].map { {value: it.downcase.tr(" ", "_"), display_name: it} })
    options.add_option(name: "stack", values: LoadBalancer.stack_options.map { {value: it.downcase, display_name: it.gsub("ip", "IP")} })
    options.add_option(name: "src_port")
    options.add_option(name: "dst_port")
    options.add_option(name: "health_check_endpoint")
    options.add_option(name: "health_check_protocol", values: ["http", "https", "tcp"].map { {value: it, display_name: it.upcase} })
    options.add_option(name: "cert_enabled", values: ["1"])
    options.serialize
  end
end
