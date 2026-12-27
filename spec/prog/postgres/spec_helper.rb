# frozen_string_literal: true

require_relative "../../model/spec_helper"

RSpec.configure do |config|
  config.include(Module.new do
    def create_read_replica_resource(parent:)
      pr = create_postgres_resource(project:, location_id:)
      pr.update(parent_id: parent.id)
      pr.strand.update(label: "wait")
      pr
    end

    def enable_sync_replication
      MinioCluster.create(project_id: Config.postgres_service_project_id, location_id:, name: "pgminio", admin_user: "root", admin_password: "root")
      postgres_resource.update(ha_type: PostgresResource::HaType::SYNC)
    end

    def create_standby(label: "wait", synchronization_status: "ready")
      postgres_server
      standby = create_postgres_server(resource: postgres_resource, timeline: postgres_timeline, is_representative: false)
      standby.update(synchronization_status:)
      standby.strand.update(label:)
      standby
    end

    def expect_postgres_unit(nx, *states)
      expect(nx.postgres_server.vm.sshable).to receive(:_cmd).with("systemctl show --property ActiveState --value postgresql@#{nx.postgres_server.version}-main", timeout: 15).and_return(*states.map { "#{it}\n" }).exactly(states.size).times
    end

    def expect_host_link_restored(vm)
      name = vm.inhost_name
      {
        "timeout 10 sudo ip link set vetho#{name} up" => "",
        "sudo ip route replace #{vm.ip4} dev vetho#{name}" => ("" if vm.ip4),
        "sudo ip netns exec #{name} cat /sys/class/net/vethi#{name}/address" => "02:00:5e:10:20:30\n",
        "sudo ip route replace #{vm.ephemeral_net6} via fe80::0000:5eff:fe10:2030 dev vetho#{name}" => "",
      }.compact.each { |command, output| expect(vm.vm_host.sshable).to receive(:_cmd).with(command, timeout: 15).and_return(output).ordered }
    end

    def create_standby_nexus(prime_sshable: false)
      server
      standby_record = create_postgres_server(
        resource: postgres_resource, timeline: postgres_timeline,
        is_representative: false,
      )
      standby_nx = described_class.new(standby_record.strand)
      ps = standby_nx.postgres_server
      resource = ps.resource
      rep = resource.representative_server
      if prime_sshable
        rep.vm.associations[:sshable] = rep.vm.sshable
        [standby_nx, rep.vm.sshable]
      else
        standby_nx
      end
    end
  end)
end
