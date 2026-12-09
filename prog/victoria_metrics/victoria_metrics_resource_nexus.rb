# frozen_string_literal: true

require_relative "../../lib/util"

class Prog::VictoriaMetrics::VictoriaMetricsResourceNexus < Prog::Base
  subject_is :victoria_metrics_resource

  frame_accessor :dns_checked_at

  def self.assemble(project_id, name, location_id, admin_user, vm_size, storage_size_gib, retention_days: nil)
    project = Project[project_id]
    fail "No existing project" unless project

    location = Location[location_id]
    fail "No existing location" unless location

    Validation.validate_name(name)
    Validation.validate_victoria_metrics_username(admin_user)
    Validation.validate_vm_size(vm_size, "x64")
    storage_size_gib = Validation.validate_victoria_metrics_storage_size(storage_size_gib)

    DB.transaction do
      ubid = VictoriaMetricsResource.generate_ubid
      root_cert_1, root_cert_key_1 = Util.create_root_certificate(common_name: "#{ubid} Root Certificate Authority", duration: 60 * 60 * 24 * 365 * 5)
      root_cert_2, root_cert_key_2 = Util.create_root_certificate(common_name: "#{ubid} Root Certificate Authority", duration: 60 * 60 * 24 * 365 * 5)

      values = {
        name:,
        location_id: location.id,
        admin_user:,
        admin_password: SecureRandom.urlsafe_base64(15),
        root_cert_1:,
        root_cert_key_1:,
        root_cert_2:,
        root_cert_key_2:,
        target_vm_size: vm_size,
        target_storage_size_gib: storage_size_gib,
        project_id: project.id,
      }
      values[:retention_days] = retention_days if retention_days
      victoria_metrics_resource = VictoriaMetricsResource.create(values)

      firewall = Firewall.create(name: "#{victoria_metrics_resource.ubid}-firewall", location_id: location.id, description: "VictoriaMetrics default firewall", project_id: Config.victoria_metrics_service_project_id)

      private_subnet_id = Prog::Vnet::SubnetNexus.assemble(Config.victoria_metrics_service_project_id, name: "#{victoria_metrics_resource.ubid}-subnet", location_id: location.id, firewall_id: firewall.id).id
      victoria_metrics_resource.update(private_subnet_id:)
      victoria_metrics_resource.set_firewall_rules

      Prog::VictoriaMetrics::VictoriaMetricsServerNexus.assemble(victoria_metrics_resource.id, is_representative: true)

      Strand.create_with_id(victoria_metrics_resource, prog: "VictoriaMetrics::VictoriaMetricsResourceNexus", label: "wait_servers")
    end
  end

  label def wait_servers
    register_deadline("wait", 10 * 60, message: "finish provisioning servers")

    if victoria_metrics_resource.servers.all? { it.strand.label == "wait" }
      hop_refresh_dns_record
    end

    nap 10
  end

  label def refresh_dns_record
    decr_refresh_dns_record

    if (dns_zone = victoria_metrics_resource.dns_zone) && (server = victoria_metrics_resource.representative_server)
      record_name = victoria_metrics_resource.hostname
      dns_zone.delete_record(record_name:)
      dns_zone.insert_record(record_name:, type: "A", ttl: 10, data: server.vm.ip4_string)
      dns_zone.insert_record(record_name:, type: "AAAA", ttl: 10, data: server.vm.ip6_string)
      self.dns_checked_at = Time.now.to_i
    end

    hop_wait
  end

  label def wait
    if victoria_metrics_resource.certificate_last_checked_at < Time.now - 60 * 60 * 24 * 30 # ~1 month
      hop_refresh_certificates
    end

    when_reconfigure_set? do
      hop_reconfigure
    end

    when_refresh_dns_record_set? do
      hop_refresh_dns_record
    end

    check_all_dns_records

    nap 6 * 60 * 60
  end

  label def refresh_certificates
    if OpenSSL::X509::Certificate.new(victoria_metrics_resource.root_cert_1).not_after < Time.now + 60 * 60 * 24 * 30 * 5
      victoria_metrics_resource.root_cert_1, victoria_metrics_resource.root_cert_key_1 = victoria_metrics_resource.root_cert_2, victoria_metrics_resource.root_cert_key_2
      victoria_metrics_resource.root_cert_2, victoria_metrics_resource.root_cert_key_2 = Util.create_root_certificate(common_name: "#{victoria_metrics_resource.ubid} Root Certificate Authority", duration: 60 * 60 * 24 * 365 * 10)
      VictoriaMetricsServer.incr_reconfigure(victoria_metrics_resource.servers_dataset.select(:id))
    end

    victoria_metrics_resource.certificate_last_checked_at = Time.now
    victoria_metrics_resource.save_changes

    hop_wait
  end

  label def reconfigure
    decr_reconfigure
    server_ids = victoria_metrics_resource.servers_dataset.select(:id)
    VictoriaMetricsServer.incr_reconfigure(server_ids)
    VictoriaMetricsServer.incr_restart(server_ids)
    hop_wait
  end

  label def destroy
    register_deadline(nil, 10 * 60, message: "finish destroying")
    decr_destroy

    victoria_metrics_resource.dns_zone&.delete_record(record_name: victoria_metrics_resource.hostname)

    victoria_metrics_resource.private_subnet.firewalls.each(&:destroy)
    victoria_metrics_resource.private_subnet.incr_destroy

    VictoriaMetricsServer.incr_destroy(victoria_metrics_resource.servers_dataset.select(:id))
    hop_wait_servers_destroyed
  end

  label def wait_servers_destroyed
    nap 10 unless victoria_metrics_resource.servers.empty?
    Page.incr_resolve(Page.active.for_resource(victoria_metrics_resource.id).select(:id))
    victoria_metrics_resource.destroy

    pop "destroyed"
  end

  def check_all_dns_records
    return unless victoria_metrics_resource.dns_zone

    now = Time.now.to_i
    return if dns_checked_at&.>(now - 6 * 60 * 60)

    self.dns_checked_at = now
    dns_failures = victoria_metrics_resource.check_all_dns_records
    dns_tag = ["VictoriaMetrics-DNS-Record-Failure", victoria_metrics_resource.ubid]

    if dns_failures.empty?
      Page.from_tag_parts(*dns_tag)&.incr_resolve
    else
      Prog::PageNexus.assemble("VictoriaMetrics DNS record lookup failure", dns_tag, victoria_metrics_resource.ubid, resource_id: victoria_metrics_resource.id, extra_data: {dns_failures:})
    end
  end
end
