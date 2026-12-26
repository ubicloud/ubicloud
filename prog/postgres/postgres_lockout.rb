# frozen_string_literal: true

class Prog::Postgres::PostgresLockout < Prog::Base
  subject_is :postgres_server
  frame_reader :mechanism, :abandonable
  frame_accessor :nic_removal_checks

  FENCED = "fenced"
  FAILED = "failed"
  NOT_APPLICABLE = "not_applicable"
  AVAILABLE = "available"

  label def start
    outcome = begin
      send("lockout_with_#{mechanism}")
    rescue => ex
      Clog.emit("Postgres lockout attempt failed", Util.exception_to_hash(ex, into: {postgres_lockout_failed: {server_ubid: postgres_server.ubid, mechanism:}}))
      FAILED
    end

    if outcome == FENCED
      Clog.emit("Fenced unresponsive primary", {fenced_unresponsive_primary: {server_ubid: postgres_server.ubid, mechanism:}})
    end

    pop({"mechanism" => mechanism, "outcome" => outcome})
  end

  def answers?(session: nil)
    postgres_server.run_query("SELECT 1", statement_timeout: 8, timeout: 10, session:)
    true
  rescue Sshable::SshError
    false
  end

  def answers_in_new_session?
    session = postgres_server.vm.sshable.start_fresh_session(timeout: 2)
    answers?(session:)
  rescue Net::SSH::Exception, *Sshable::SSH_CONNECTION_ERRORS
    false
  ensure
    session&.shutdown!
  end

  def answers_once_connected?
    postgres_server.vm.sshable.cmd("true", timeout: 15)
    answers?
  end

  def lockout_with_pg_stop
    return AVAILABLE if abandonable && answers_once_connected?

    begin
      postgres_server.set_autostart(false)
    rescue Sshable::SshError => ex
      Clog.emit("Failed to turn off autostart of locked out Postgres", Util.exception_to_hash(ex, into: {postgres_server_id: postgres_server.id}))
      stop_postgres
      return FAILED
    end

    stop_postgres
    FENCED
  end

  def stop_postgres
    postgres_server.vm.sshable.cmd(
      "timeout 10 sudo pg_ctlcluster :version main stop -m immediate",
      version: postgres_server.version,
      timeout: 15,
    )
  rescue Sshable::SshError => ex
    raise unless ex.exit_code == 2 && postgres_server.postgres_stopped?
  end

  def lockout_with_hba
    return AVAILABLE if abandonable && answers_once_connected?

    postgres_server.vm.sshable.cmd(
      "timeout 10 sudo postgres/bin/lockout-hba :version",
      version: postgres_server.version,
      timeout: 15,
    )
    FENCED
  end

  def lockout_with_host_routing
    return NOT_APPLICABLE unless (vm_host = postgres_server.vm.vm_host)

    if abandonable
      vm_host.sshable.cmd("true", timeout: 15)
      return AVAILABLE if answers_in_new_session?
    end

    vm_host.sshable.cmd(
      "timeout 10 sudo ip link set :interface down", interface: "vetho#{postgres_server.vm.inhost_name}",
      timeout: 15,
    )
    postgres_server.vm.incr_keep_link_down unless postgres_server.vm.keep_link_down_set?(cached: false)
    FENCED
  end

  def lockout_with_detach_nic
    return NOT_APPLICABLE unless (network_interface_id = postgres_server.vm.user_nic.nic_aws_resource&.network_interface_id)

    client = postgres_server.vm.location.location_credential_aws.client
    attachment = client.describe_network_interfaces(network_interface_ids: [network_interface_id]).network_interfaces.first.attachment
    return FENCED if attachment.nil? || attachment.status == "detached"
    return AVAILABLE if attachment.status != "detaching" && call_off_nic_removal?
    return FAILED unless await_nic_removal?

    client.detach_network_interface(attachment_id: attachment.attachment_id, force: true) unless attachment.status == "detaching"
    nap 1
  end

  MAX_NIC_REMOVAL_CHECKS = 30

  def call_off_nic_removal?
    abandonable && nic_removal_checks.nil? && answers_in_new_session?
  end

  def await_nic_removal?
    self.nic_removal_checks = nic_removal_checks.to_i + 1
    nic_removal_checks <= MAX_NIC_REMOVAL_CHECKS
  end

  def lockout_with_delete_nic
    vm = postgres_server.vm
    credential = vm.location.location_credential_gcp
    client = credential.compute_client
    request = {project: credential.project_id, zone: "#{vm.location.name.delete_prefix("gcp-")}-#{vm.vm_gcp_resource.location_az.az}", instance: vm.name}
    return FENCED if client.get(**request).network_interfaces.none? { it.name == GcpDualNicNetplan::USER_NIC_NAME }

    return AVAILABLE if call_off_nic_removal?
    return FAILED unless await_nic_removal?

    client.delete_network_interface(**request, network_interface_name: GcpDualNicNetplan::USER_NIC_NAME, request_id: strand.id)
    nap 1
  end
end
