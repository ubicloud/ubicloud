# frozen_string_literal: true

class Prog::Vnet::Gcp::NicNexus < Prog::Base
  include GcpLro

  subject_is :nic
  frame_reader :use_eip
  frame_accessor :gcp_address_name

  # These labels call the GCP API, so they run outside a transaction. Their
  # database writes go in start_transaction.
  def transaction_around_run?
    case strand.label
    when "allocate_static_ip", "wait_allocate_ip"
      false
    else
      true
    end
  end

  label def start
    register_deadline("wait", 5 * 60, message: "finish setup")

    # Record which VPC and subnet this NIC belongs to. The VPC is per (project, location)
    # and the subnet maps 1:1 to an Ubicloud PrivateSubnet. Firewall rules and tag bindings
    # are managed separately by UpdateFirewallRules when the VM is provisioned.
    ps = nic.private_subnet
    NicGcpResource.create_with_id(
      nic.id,
      vpc_name: ps.gcp_vpc.name,
      subnet_name: "ubicloud-#{ps.ubid}",
    )

    hop_wait if use_eip == false
    hop_allocate_static_ip
  end

  label def allocate_static_ip
    # GCP resource names must be 1-63 chars, lowercase alphanumeric + hyphens.
    # NIC names are "{vm_ubid}-nic" (30 chars) so this is always safe (39 chars).
    address_name = "ubicloud-#{nic.name}"
    if address_name.length > 63
      Clog.emit("GCP address name too long", {address_name:, length: address_name.length})
      nap 30
    end

    address_resource = Google::Cloud::Compute::V1::Address.new(
      name: address_name,
      address_type: "EXTERNAL",
      network_tier: nic.gcp_ipv4_network_tier,
      labels: {"ubicloud" => Config.provider_resource_tag_value},
    )

    begin
      op = addresses_client.insert(
        project: gcp_project_id,
        region: gcp_region,
        address_resource:,
      )
    rescue Google::Cloud::AlreadyExistsError
      save_static_ip_and_hop_wait(address_name)
    end
    save_gcp_op("allocate_ip", op_name: op.name, scope: "region", scope_value: gcp_region)
    self.gcp_address_name = address_name
    hop_wait_allocate_ip
  end

  label def wait_allocate_ip
    address_name = gcp_address_name
    poll_and_clear_gcp_op("allocate_ip") do |op|
      begin
        addresses_client.get(project: gcp_project_id, region: gcp_region, address: address_name)
      rescue Google::Cloud::NotFoundError
        raise "GCP static IP #{address_name} creation failed: #{op_error_message(op)}"
      end
      Clog.emit("GCP LRO error but resource exists",
        {gcp_lro_recovered: {resource: "static IP #{address_name}", error: op_error_message(op)}})
    end

    save_static_ip_and_hop_wait(address_name)
  end

  label def wait
    nap 6 * 60 * 60
  end

  label def destroy
    decr_destroy

    unless use_eip == false
      begin
        op = addresses_client.delete(project: gcp_project_id, region: gcp_region, address: "ubicloud-#{nic.name}")
        save_gcp_op("release_ip", op_name: op.name, scope: "region", scope_value: gcp_region)
        hop_wait_release_ip
      rescue Google::Cloud::NotFoundError
        nil
      end
    end

    hop_finalize_destroy
  end

  label def wait_release_ip
    poll_and_clear_gcp_op("release_ip") do |op|
      raise "GCP static IP deletion failed: #{op_error_message(op)}"
    end
    hop_finalize_destroy
  end

  label def finalize_destroy
    nic.nic_gcp_resource&.destroy
    nic.destroy
    pop "nic deleted"
  end

  private

  def save_static_ip_and_hop_wait(address_name)
    static_ip = addresses_client.get(project: gcp_project_id, region: gcp_region, address: address_name).address
    start_transaction do
      nic.nic_gcp_resource.update(static_ip:)
      emit_static_ip_created(address_name)
      hop_wait
    end
  end

  # name@region encoding: e2e cleanup grep splits the pair so it can pass
  # both --region and the IP name to `gcloud compute addresses delete`.
  def emit_static_ip_created(address_name)
    Clog.emit("GCP static IP created",
      {gcp_static_ip_created: "#{address_name}@#{gcp_region}"})
  end

  def credential
    @credential ||= nic.private_subnet.location.location_credential_gcp
  end

  def addresses_client
    @addresses_client ||= credential.addresses_client
  end

  def gcp_project_id
    @gcp_project_id ||= credential.project_id
  end

  def gcp_region
    @gcp_region ||= nic.private_subnet.location.name.delete_prefix("gcp-")
  end
end
