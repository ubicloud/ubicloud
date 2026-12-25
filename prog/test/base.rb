# frozen_string_literal: true

class Prog::Test::Base < Prog::Base
  def fail_test(msg)
    strand.update(exitval: {msg:})
    hop_failed
  end

  def verify_vm_systemd_units(vm)
    slice = vm.vm_host_slice&.inhost_name || "system.slice"
    vm_service, dnsmasq_service = [vm.inhost_name, "#{vm.inhost_name}-dnsmasq"].map { "#{it}.service" }
    expected_cgroups = {vm_service => "/#{slice}/#{vm_service}", dnsmasq_service => "/#{slice}/#{dnsmasq_service}"}
    expected_cgroups[slice] = "/#{slice}" if vm.vm_host_slice

    host = vm.vm_host.sshable
    output = host.cmd("systemctl show -p LoadState -p ActiveState -p NeedDaemonReload -p ControlGroup -p MainPID :shelljoin_units", shelljoin_units: expected_cgroups.keys)
    unit_properties = output.split("\n\n").map { |block| block.lines.to_h { |line| line.chomp.split("=", 2) } }
    fail_test "Unexpected systemctl show output for VM #{vm.ubid}: #{output}" unless unit_properties.size == expected_cgroups.size

    expected_cgroups.zip(unit_properties) do |(unit, cgroup), properties|
      expected = {"LoadState" => "loaded", "ActiveState" => "active", "NeedDaemonReload" => "no", "ControlGroup" => cgroup}
      actual = properties.slice(*expected.keys)
      fail_test "systemd unit #{unit} of VM #{vm.ubid} has #{actual}, expected #{expected}" unless actual == expected
    end

    main_pid = unit_properties.first["MainPID"]
    process_cgroup = host.cmd("cat /proc/:main_pid/cgroup", main_pid:).chomp
    fail_test "Main process of VM #{vm.ubid} is in cgroup #{process_cgroup}, expected #{expected_cgroups[vm_service]}" unless process_cgroup == "0::#{expected_cgroups[vm_service]}"
  end

  def firewall_rules_applied?(*subnets)
    subnets.none?(&:update_firewall_rules_set?) &&
      subnets.flat_map { it.vms_dataset.eager(:strand, :semaphores).all }.none? { |vm| vm.update_firewall_rules_set? || vm.strand.label != "wait" }
  end

  # Shared between bin/e2e and Prog::Test::PostgresBase.postgres_test_location_options:
  # decodes the base64-encoded credentials Config and creates LocationCredentialGcp for
  # the given location unless it already exists. project_id and service_account_email
  # are extracted from the service-account JSON so we don't carry them as separate
  # Config values.
  def self.ensure_gcp_e2e_credential(location)
    return if LocationCredentialGcp[location.id]
    credentials_json = Base64.decode64(Config.e2e_gcp_credentials_base64_json)
    parsed = JSON.parse(credentials_json)
    LocationCredentialGcp.create_with_id(location,
      credentials_json:,
      project_id: parsed["project_id"],
      service_account_email: parsed["client_email"])
  end

  # Prefer IAM assume-role auth when Config.e2e_aws_assume_role is set,
  # otherwise fall back to static access_key/secret_key
  def self.ensure_aws_e2e_credential(location)
    return if LocationCredentialAws[location.id]
    assume_role = Config.e2e_aws_assume_role
    access_key = Config.e2e_aws_access_key
    secret_key = Config.e2e_aws_secret_key
    if assume_role && (access_key || secret_key)
      raise "e2e_aws_assume_role cannot be combined with e2e_aws_access_key/e2e_aws_secret_key"
    end
    if assume_role
      LocationCredentialAws.create_with_id(location, assume_role:)
    else
      LocationCredentialAws.create_with_id(location, access_key:, secret_key:)
    end
  end
end
