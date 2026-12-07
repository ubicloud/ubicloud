# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe MinioServer do
  subject(:ms) {
    vm = create_vm
    mc = MinioCluster.create(
      location_id: Location::HETZNER_FSN1_ID,
      name: "minio-cluster-name",
      admin_user: "minio-admin",
      admin_password: "dummy-password",
      root_cert_1: "dummy-root-cert-1",
      root_cert_2: "dummy-root-cert-2",
      project_id: vm.project_id,
    )
    mp = MinioPool.create(
      cluster_id: mc.id,
      start_index: 0,
      server_count: 1,
      drive_count: 1,
      storage_size_gib: 100,
      vm_size: "standard-2",
    )

    described_class.create(
      minio_pool_id: mp.id,
      vm_id: vm.id,
      index: 0,
      cert: "cert",
    )
  }

  before do
    allow(ms.vm).to receive(:ip4).and_return("1.2.3.4")
  end

  it "returns hostname properly" do
    expect(ms.hostname).to eq("minio-cluster-name0.minio.ubicloud.com")
  end

  it "returns private ipv4 address properly" do
    ps = PrivateSubnet.create(
      name: "test-ps",
      location_id: Location::HETZNER_FSN1_ID,
      net6: "fd10:9b0b:6b4b:8fbb::/64",
      net4: "10.0.0.0/26",
      state: "waiting",
      project_id: ms.vm.project_id,
    )
    Nic.create(
      private_subnet_id: ps.id,
      private_ipv4: "192.168.0.5/32",
      private_ipv6: "fd10:9b0b:6b4b:8fbb:abc::",
      mac: "00:00:00:00:00:01",
      name: "test-nic",
      vm_id: ms.vm.id,
      state: "active",
    )
    expect(ms.private_ipv4_address).to eq("192.168.0.5")
  end

  it "returns public ipv4 address properly" do
    expect(ms.public_ipv4_address).to eq("1.2.3.4")
  end

  it "returns minio cluster properly" do
    expect(ms.cluster.name).to eq("minio-cluster-name")
  end

  describe "#minio_volumes" do
    it "returns minio volumes properly for a single drive single server cluster" do
      expect(ms.minio_volumes).to eq("/minio/dat1")
    end

    it "returns minio volumes properly for a multi drive single server cluster" do
      ms.pool.update(drive_count: 4)
      expect(ms.minio_volumes).to eq("/minio/dat{1...4}")
    end

    it "returns minio volumes properly for a multi drive multi server cluster" do
      ms.pool.update(drive_count: 4, server_count: 2)
      expect(ms.minio_volumes).to eq("https://minio-cluster-name{0...1}.minio.ubicloud.com:9000/minio/dat{1...2}")
    end
  end

  it "initiates a new health monitor session" do
    forward = instance_double(Net::SSH::Service::Forward)
    expect(forward).to receive(:local)
    session = Net::SSH::Connection::Session.allocate
    expect(session).to receive(:forward).and_return(forward)
    sshable = Sshable.new
    expect(sshable).to receive(:start_fresh_session).and_return(session)
    expect(ms.vm).to receive(:sshable).and_return(sshable)
    expect(UNIXServer).to receive(:new)
    expect(Minio::Client).to receive(:new)
    expect(ms).to receive(:private_ipv4_address).and_return("192.168.1.1")
    ms.init_health_monitor_session
  end

  it "checks pulse using hostname for multiple servers" do
    session = {
      ssh_session: Net::SSH::Connection::Session.allocate,
      minio_client: Minio::Client.new(endpoint: "https://1.2.3.4:9000", access_key: "dummy-key", secret_key: "dummy-secret", ssl_ca_data: "data"),
    }

    expect(ms).not_to receive(:incr_checkup)
    ms.pool.update(server_count: 2)

    stub_request(:get, "https://1.2.3.4:9000/minio/admin/v3/info").to_return(status: 200, body: JSON.generate({servers: [{state: "online", endpoint: "#{ms.hostname}:9000", drives: [{state: "ok"}]}]}))
    pulse = ms.check_pulse(session:, previous_pulse: {reading: "down", reading_rpt: 5, reading_chg: Time.now - 30})
    expect(pulse[:reading]).to eq "up"

    stub_request(:get, "https://1.2.3.4:9000/minio/admin/v3/info").to_return(status: 200, body: JSON.generate({servers: [
      {state: "online", endpoint: "minio-cluster-name1.minio.ubicloud.com:9000", drives: [{state: "ok"}]},
      {state: "online", endpoint: "#{ms.hostname}:9000", drives: [{state: "faulty"}]},
    ]}))
    pulse = ms.check_pulse(session:, previous_pulse: {})
    expect(pulse[:reading]).to eq "down"

    stub_request(:get, "https://1.2.3.4:9000/minio/admin/v3/info").to_return(status: 200, body: JSON.generate({servers: [{state: "offline", endpoint: "#{ms.hostname}:9000"}]}))
    pulse = ms.check_pulse(session:, previous_pulse: {})
    expect(pulse[:reading]).to eq "down"
  end

  it "matches its own entry by hostname for a multi server cluster without a dns zone" do
    ms.pool.update(server_count: 2)
    other_vm = create_vm(project_id: ms.cluster.project_id, name: "test-vm-2")
    described_class.create(minio_pool_id: ms.pool.id, vm_id: other_vm.id, index: 1, cert: "cert2")
    expect(ms.cluster.dns_zone).to be_nil

    client = Minio::Client.new(endpoint: "https://1.2.3.4:9000", access_key: "dummy-key", secret_key: "dummy-secret", ssl_ca_data: "data")
    stub_request(:get, "https://1.2.3.4:9000/minio/admin/v3/info").to_return(status: 200, body: JSON.generate({servers: [
      {state: "online", endpoint: "minio-cluster-name1.minio.ubicloud.com:9000", drives: [{state: "ok"}]},
      {state: "online", endpoint: "#{ms.hostname}:9000", drives: [{state: "ok"}]},
    ]}))

    data = ms.server_data(client)
    expect(data["endpoint"]).to eq "#{ms.hostname}:9000"
  end

  it "checks pulse without endpoint for single server" do
    session = {
      ssh_session: Net::SSH::Connection::Session.allocate,
      minio_client: Minio::Client.new(endpoint: "https://1.2.3.4:9000", access_key: "dummy-key", secret_key: "dummy-secret", ssl_ca_data: "data"),
    }

    expect(ms.vm).not_to receive(:ip4)
    expect(ms).not_to receive(:incr_checkup)

    stub_request(:get, "https://1.2.3.4:9000/minio/admin/v3/info").to_return(status: 200, body: JSON.generate({servers: [{state: "online", endpoint: "1.2.3.4:9000", drives: [{state: "ok"}]}]}))
    ms.check_pulse(session:, previous_pulse: {reading: "down", reading_rpt: 5, reading_chg: Time.now - 30})

    stub_request(:get, "https://1.2.3.4:9000/minio/admin/v3/info").to_return(status: 200, body: JSON.generate({servers: [{state: "online", endpoint: "1.2.3.4:9000", drives: [{state: "faulty"}]}]}))
    ms.check_pulse(session:, previous_pulse: {})

    stub_request(:get, "https://1.2.3.4:9000/minio/admin/v3/info").to_return(status: 200, body: JSON.generate({servers: [{state: "offline", endpoint: "1.2.3.4:9000"}]}))
    ms.check_pulse(session:, previous_pulse: {})
  end

  it "increments checkup semaphore if pulse is down for a while" do
    session = {
      ssh_session: Net::SSH::Connection::Session.allocate,
      minio_client: instance_double(Minio::Client),
    }

    expect(session[:minio_client]).to receive(:admin_info).and_raise(RuntimeError)
    expect(ms).to receive(:incr_checkup)
    ms.check_pulse(session:, previous_pulse: {reading: "down", reading_rpt: 5, reading_chg: Time.now - 30})
  end

  it "needs event loop for pulse check" do
    expect(ms).to be_needs_event_loop_for_pulse_check
  end

  it "generates /etc/hosts entries properly when there are multiple servers" do
    vm2 = create_vm(project_id: ms.cluster.project_id, name: "test-vm-2")
    AssignedVmAddress.create(dst_vm_id: vm2.id, ip: "1.1.1.2/32")
    described_class.create(
      minio_pool_id: ms.pool.id,
      vm_id: vm2.id,
      index: 1,
      cert: "cert2",
    )

    expect(ms.generate_etc_hosts_entry).to eq("127.0.0.1 minio-cluster-name0.minio.ubicloud.com\n1.1.1.2 minio-cluster-name1.minio.ubicloud.com")
  end

  describe "#init_metrics_export_session" do
    it "returns a session hash with a fresh ssh session" do
      Sshable.create_with_id(ms.vm, host: "1.2.3.4")
      session = Net::SSH::Connection::Session.allocate
      expect(ms.vm.sshable).to receive(:start_fresh_session).and_return(session)
      expect(ms.init_metrics_export_session).to eq({ssh_session: session})
    end
  end

  describe "#metrics_config" do
    it "scrapes the node and cluster collectors on the first server with a token minio accepts" do
      expect(Config).to receive(:monitoring_service_project_id).and_return("d272dc1f-52ba-4e52-9bcc-f90dce42a226")
      config = ms.metrics_config

      expect(config[:endpoints].map { it[:url] }).to eq(%w[
        https://localhost:9000/minio/metrics/v3/api/requests
        https://localhost:9000/minio/metrics/v3/system
        https://localhost:9000/minio/metrics/v3/debug/go
        https://localhost:9000/minio/metrics/v3/scanner
        https://localhost:9000/minio/metrics/v3/cluster/health
        https://localhost:9000/minio/metrics/v3/cluster/usage/objects
        https://localhost:9000/minio/metrics/v3/cluster/erasure-set
      ])
      claims, header = JWT.decode(config[:endpoints].first[:bearer_token], "dummy-password", true, {algorithm: "HS512"})
      expect(claims).to eq({"sub" => "minio-admin", "iss" => "prometheus"})
      expect(header["alg"]).to eq("HS512")
      expect(config[:additional_labels]).to eq({ubicloud_resource_id: ms.cluster.ubid, instance: ms.ubid})
      expect(config[:metrics_dir]).to eq("/home/ubi/minio/metrics")
      expect(config[:project_id]).to eq("d272dc1f-52ba-4e52-9bcc-f90dce42a226")
    end

    it "scrapes the cluster collectors on the lowest index server when indexes do not start from 0" do
      ms.update(index: 4)
      expect(ms.metrics_config[:endpoints].map { it[:url] }).to include("https://localhost:9000/minio/metrics/v3/cluster/health")
    end

    it "scrapes only the node collectors on other servers" do
      ms.update(index: 5)
      described_class.create(minio_pool_id: ms.pool.id, vm_id: create_vm(project_id: ms.cluster.project_id, name: "test-vm-2").id, index: 4)
      expect(ms.metrics_config[:endpoints].map { it[:url] }).to eq(%w[
        https://localhost:9000/minio/metrics/v3/api/requests
        https://localhost:9000/minio/metrics/v3/system
        https://localhost:9000/minio/metrics/v3/debug/go
        https://localhost:9000/minio/metrics/v3/scanner
      ])
    end
  end

  describe "#url" do
    before do
      minio_project = Project.create(name: "default")
      allow(Config).to receive(:minio_service_project_id).and_return(minio_project.id)
    end

    it "returns url properly" do
      DnsZone.create(project_id: Config.minio_service_project_id, name: Config.minio_host_name)
      expect(ms.server_url).to eq("https://minio-cluster-name.minio.ubicloud.com:9000")
    end

    it "returns ip address when dns zone is not found" do
      expect(ms.vm).to receive(:ip4).and_return("10.10.10.10")
      expect(ms.server_url).to eq("https://10.10.10.10:9000")
    end
  end
end
