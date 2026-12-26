# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Prog::Postgres::PostgresLockout do
  subject(:nx) { described_class.new(st) }

  let(:project) { Project.create(name: "test-project") }
  let(:postgres_resource) { create_postgres_resource(project:, location_id:) }
  let(:postgres_timeline) { create_postgres_timeline(location_id:) }
  let(:postgres_server) { create_postgres_server(resource: postgres_resource, timeline: postgres_timeline) }
  let(:st) { postgres_server.strand }
  let(:server) { nx.postgres_server }
  let(:sshable) { server.vm.sshable }
  let(:resource) { postgres_resource }
  let(:service_project) { Project.create(name: "postgres-service-project") }
  let(:location_id) { Location::HETZNER_FSN1_ID }

  let(:private_subnet) {
    PrivateSubnet.create(
      name: "pg-subnet", project_id: project.id, location_id:,
      net4: "172.0.0.0/26", net6: "fdfa:b5aa:14a3:4a3d::/64",
    )
  }

  let(:autostart_off_cmd) { "echo disabled | sudo tee /etc/postgresql/18/main/start.conf > /dev/null && sudo sync /etc/postgresql/18/main/start.conf" }

  describe "#start" do
    it "reports which mechanism fenced the server" do
      expect(sshable).to receive(:_cmd).with(autostart_off_cmd, timeout: 15).and_return("")
      expect(sshable).to receive(:_cmd).with("timeout 10 sudo pg_ctlcluster 18 main stop -m immediate", timeout: 15).and_return("")
      expect(sshable).to receive(:_cmd).with("timeout 10 sudo postgres/bin/lockout-hba 18", timeout: 15).and_return("")
      ["pg_stop", "hba"].each do |mechanism|
        refresh_frame(nx, new_frame: {"mechanism" => mechanism})
        expect(Clog).to receive(:emit).with("Fenced unresponsive primary", {fenced_unresponsive_primary: {server_ubid: server.ubid, mechanism:}})
        expect { nx.start }.to exit({"mechanism" => mechanism, "outcome" => "fenced"})
      end
    end

    it "reports a failure for any error, so that the strand always exits" do
      refresh_frame(nx, new_frame: {"mechanism" => "hba"})
      [
        Sshable::SshError.new("", "", "", 1, nil), Errno::ECONNREFUSED.new, Net::SSH::AuthenticationFailed.new("boom"),
        Seahorse::Client::NetworkingError.new(Errno::ECONNREFUSED.new), Aws::Errors::MissingCredentialsError.new,
        Google::Cloud::UnavailableError.new("boom"), Faraday::ConnectionFailed.new("boom"),
      ].each do |error|
        expect(sshable).to receive(:_cmd).and_raise(error)
        expect(Clog).to receive(:emit).with("Postgres lockout attempt failed", hash_including(postgres_lockout_failed: {server_ubid: server.ubid, mechanism: "hba"})).and_call_original
        expect { nx.start }.to exit({"mechanism" => "hba", "outcome" => "failed"})
      end
    end
  end

  it "counts a server that is down already, as it cannot start any more, but not one that is just starting" do
    refresh_frame(nx, new_frame: {"mechanism" => "pg_stop"})
    {"failed" => "fenced", "activating" => "failed", Errno::ECONNREFUSED.new => "failed"}.each do |state, outcome|
      expect(sshable).to receive(:_cmd).with(autostart_off_cmd, timeout: 15).and_return("").ordered
      expect(sshable).to receive(:_cmd).with("timeout 10 sudo pg_ctlcluster 18 main stop -m immediate", timeout: 15).and_raise(Sshable::SshError.new("stop", "", "Cluster is not running.", 2, nil)).ordered
      expectation = expect(sshable).to receive(:_cmd).with("systemctl show --property ActiveState --value postgresql@18-main", timeout: 15).ordered
      state.is_a?(String) ? expectation.and_return("#{state}\n") : expectation.and_raise(state)
      expect { nx.start }.to exit({"mechanism" => "pg_stop", "outcome" => outcome})
    end
  end

  it "does not count a stop that a reboot would undo" do
    expect(sshable).to receive(:_cmd).with(autostart_off_cmd, timeout: 15).and_raise(Sshable::SshError.new("tee", "", "Read-only file system", 1, nil)).ordered
    expect(sshable).to receive(:_cmd).with("timeout 10 sudo pg_ctlcluster 18 main stop -m immediate", timeout: 15).and_return("").ordered
    expect(nx.lockout_with_pg_stop).to eq("failed")
  end

  describe "a lockout started by a failed health check" do
    let(:look) { [/\APGOPTIONS=-c\\ statement_timeout\\=8s psql -U postgres -d postgres/, {stdin: "SELECT 1", timeout: 10}] }

    before { refresh_frame(nx, new_frame: {"mechanism" => "pg_stop", "abandonable" => true}) }

    def expect_look(**extra)
      expect(sshable).to receive(:_cmd).with(look[0], **look[1], **extra).ordered
    end

    def expect_connected
      expect(sshable).to receive(:_cmd).with("true", timeout: 15).and_return("").ordered
    end

    it "leaves a primary that answers again alone" do
      ["pg_stop", "hba"].each do |mechanism|
        refresh_frame(nx, new_values: {"mechanism" => mechanism})
        expect_connected
        expect_look.and_return("1\n")
        expect { nx.start }.to exit({"mechanism" => mechanism, "outcome" => "available"})
      end
    end

    it "locks out a primary that does not answer" do
      {"pg_stop" => "timeout 10 sudo pg_ctlcluster 18 main stop -m immediate", "hba" => "timeout 10 sudo postgres/bin/lockout-hba 18"}.each do |mechanism, command|
        refresh_frame(nx, new_values: {"mechanism" => mechanism})
        expect_connected
        expect_look.and_raise(Sshable::SshTimeout.new("psql", "", "", nil, nil))
        expect(sshable).to receive(:_cmd).with(autostart_off_cmd, timeout: 15).and_return("").ordered if mechanism == "pg_stop"
        expect(sshable).to receive(:_cmd).with(command, timeout: 15).and_return("").ordered
        expect { nx.start }.to exit({"mechanism" => mechanism, "outcome" => "fenced"})
      end
    end

    it "looks only once it is connected, so that a network that comes back meanwhile is seen" do
      network = false
      expect(sshable).to receive(:_cmd).with("true", timeout: 15) { network = true }
      expect(sshable).to receive(:_cmd).with(look[0], **look[1]) { network ? "1\n" : raise(Sshable::SshTimeout.new("psql", "", "", nil, nil)) }
      expect { nx.start }.to exit({"mechanism" => "pg_stop", "outcome" => "available"})
    end

    describe "that cuts the primary off from outside" do
      let(:session) { instance_double(Net::SSH::Connection::Session, shutdown!: nil) }
      let(:link_down) { "timeout 10 sudo ip link set vetho#{server.vm.inhost_name} down" }

      before do
        server.vm.update(vm_host_id: create_vm_host(location_id:).id)
        refresh_frame(nx, new_values: {"mechanism" => "host_routing"})
      end

      it "looks from outside once the host is reached, and leaves a primary that answers alone" do
        reached = false
        expect(server.vm.vm_host.sshable).to receive(:_cmd).with("true", timeout: 15) { reached = true }
        expect(sshable).to receive(:start_fresh_session).with(timeout: 2) { reached ? session : raise(Net::SSH::ConnectionTimeout) }
        expect(session).to receive(:shutdown!)
        expect_look(session:).and_return("1\n")
        expect { nx.start }.to exit({"mechanism" => "host_routing", "outcome" => "available"})
      end

      it "cuts off a primary that cannot be reached, or does not answer" do
        [Net::SSH::ConnectionTimeout.new, Net::SSH::AuthenticationFailed.new("boom")].each do |error|
          expect(server.vm.vm_host.sshable).to receive(:_cmd).with("true", timeout: 15).and_return("").ordered
          expect(sshable).to receive(:start_fresh_session).with(timeout: 2).and_raise(error).ordered
          expect(server.vm.vm_host.sshable).to receive(:_cmd).with(link_down, timeout: 15).and_return("").ordered
          expect { nx.start }.to exit({"mechanism" => "host_routing", "outcome" => "fenced"})
        end
      end
    end
  end

  describe "#lockout_with_host_routing" do
    let(:vm_host) { create_vm_host(location_id:) }
    let(:vm_host_sshable) { vm_host.sshable }

    before do
      server.vm.update(vm_host_id: vm_host.id)
      allow(server.vm).to receive(:vm_host).and_return(vm_host)
    end

    it "takes the interface of the VM down on its host" do
      expect(vm_host_sshable).to receive(:_cmd).with(
        "timeout 10 sudo ip link set vetho#{server.vm.inhost_name} down",
        timeout: 15,
      ).and_return("")
      expect(nx.lockout_with_host_routing).to eq("fenced")
      expect(server.vm.keep_link_down_set?(cached: false)).to be true
    end

    it "marks the VM only once, and not if the link could not be taken down" do
      link_down = "timeout 10 sudo ip link set vetho#{server.vm.inhost_name} down"
      server.vm.incr_keep_link_down
      expect(vm_host_sshable).to receive(:_cmd).with(link_down, timeout: 15).and_return("")
      expect(nx.lockout_with_host_routing).to eq("fenced")
      expect(Semaphore.where(strand_id: server.vm.id, name: "keep_link_down").count).to eq(1)

      server.vm.decr_keep_link_down
      expect(vm_host_sshable).to receive(:_cmd).with(link_down, timeout: 15).and_raise(Errno::ECONNREFUSED)
      expect { nx.lockout_with_host_routing }.to raise_error(Errno::ECONNREFUSED)
      expect(server.vm.keep_link_down_set?(cached: false)).to be false
    end

    it "is not applicable to a VM without a host" do
      allow(server.vm).to receive(:vm_host).and_call_original
      server.vm.update(vm_host_id: nil)
      expect(nx.lockout_with_host_routing).to eq("not_applicable")
    end
  end

  describe "#lockout_with_detach_nic" do
    let(:aws_location) {
      loc = Location.create(name: "us-west-2", display_name: "aws-us-west-2", ui_name: "aws-us-west-2", visible: true, provider: "aws", project_id: project.id)
      LocationCredentialAws.create_with_id(loc, access_key: "k", secret_key: "s")
      LocationAz.create(location_id: loc.id, az: "a", zone_id: "usw2-az1")
      loc
    }
    let(:aws_resource) { create_postgres_resource(project:, location_id: aws_location.id) }
    let(:aws_server) { create_postgres_server(resource: aws_resource, timeline: postgres_timeline) }
    let(:aws_nx) { described_class.new(aws_server.strand) }
    let(:ec2_client) { Aws::EC2::Client.new(stub_responses: true) }

    before do
      NicAwsResource.create_with_id(aws_server.vm.nics.first, network_interface_id: "eni-abc")
      allow(Aws::EC2::Client).to receive(:new).with(credentials: anything, region: "us-west-2", retry_limit: 3).and_return(ec2_client)
    end

    def stub_attachment(attachment)
      ec2_client.stub_responses(:describe_network_interfaces, network_interfaces: [{network_interface_id: "eni-abc", attachment:}])
    end

    it "leaves a primary that answers again attached, but does not go back on a detachment that was started" do
      refresh_frame(aws_nx, new_frame: {"mechanism" => "detach_nic", "abandonable" => true})
      sshable = aws_nx.postgres_server.vm.sshable
      session = instance_double(Net::SSH::Connection::Session, shutdown!: nil)
      expect(sshable).to receive(:start_fresh_session).with(timeout: 2).and_return(session)
      expect(sshable).to receive(:_cmd).with(/psql/, stdin: "SELECT 1", timeout: 10, session:).and_return("1\n")
      stub_attachment({attachment_id: "eni-attach-123", status: "attached"})
      expect(ec2_client).not_to receive(:detach_network_interface)
      expect { aws_nx.start }.to exit({"mechanism" => "detach_nic", "outcome" => "available"})

      stub_attachment({attachment_id: "eni-attach-123", status: "detaching"})
      expect { aws_nx.start }.to nap(1)
    end

    it "detaches the tracked ENI, and reports the server fenced only once AWS reports it detached" do
      refresh_frame(aws_nx, new_frame: {"mechanism" => "detach_nic"})
      stub_attachment({attachment_id: "eni-attach-123", status: "attached"})
      expect(ec2_client).to receive(:detach_network_interface).with(attachment_id: "eni-attach-123", force: true).once.and_call_original
      expect { aws_nx.start }.to nap(1)

      stub_attachment({attachment_id: "eni-attach-123", status: "detaching"})
      expect { aws_nx.start }.to nap(1)

      stub_attachment({attachment_id: "eni-attach-123", status: "detached"})
      expect { aws_nx.start }.to exit({"mechanism" => "detach_nic", "outcome" => "fenced"})
    end

    it "gives up on a detachment that does not take effect, so that the next attempt asks again" do
      refresh_frame(aws_nx, new_frame: {"mechanism" => "detach_nic", "nic_removal_checks" => 30})
      ["attached", "detaching"].each do |status|
        stub_attachment({attachment_id: "eni-attach-123", status:})
        expect(ec2_client).not_to receive(:detach_network_interface)
        expect { aws_nx.start }.to exit({"mechanism" => "detach_nic", "outcome" => "failed"})
      end
    end

    it "reports a failure if the AWS API cannot be reached" do
      refresh_frame(aws_nx, new_frame: {"mechanism" => "detach_nic"})
      ec2_client.stub_responses(:describe_network_interfaces, Seahorse::Client::NetworkingError.new(Errno::ECONNREFUSED.new))
      expect { aws_nx.start }.to exit({"mechanism" => "detach_nic", "outcome" => "failed"})
    end

    it "is not applicable to a server whose ENI was never created" do
      aws_server.vm.nics.first.nic_aws_resource.destroy
      expect(described_class.new(aws_server.strand.reload).lockout_with_detach_nic).to eq("not_applicable")
    end

    it "reports the server fenced without detaching an already detached ENI" do
      refresh_frame(aws_nx, new_frame: {"mechanism" => "detach_nic"})
      ec2_client.stub_responses(:describe_network_interfaces, network_interfaces: [{network_interface_id: "eni-abc"}])
      expect(ec2_client).not_to receive(:detach_network_interface)
      expect { aws_nx.start }.to exit({"mechanism" => "detach_nic", "outcome" => "fenced"})
    end
  end

  describe "#lockout_with_delete_nic" do
    let(:v1) { Google::Cloud::Compute::V1 }
    let(:gcp_location) { Location[name: "gcp-us-central1"] }
    let(:gcp_resource) { create_postgres_resource(project:, location_id: gcp_location.id) }
    let(:gcp_server) {
      vm = Prog::Vm::Nexus.assemble_with_sshable(project.id, location_id: gcp_location.id, size: "c4a-standard-lssd-4", arch: "arm64",
        unix_user: "ubi", boot_image: "ubuntu-jammy").subject
      server = PostgresServer.create(timeline: create_postgres_timeline(location_id: gcp_location.id), resource: gcp_resource,
        vm_id: vm.id, is_representative: true, synchronization_status: "ready", timeline_access: "push", version: "17")
      Strand.create_with_id(server, prog: "Postgres::PostgresLockout", label: "start", stack: [{"mechanism" => "delete_nic"}])
      server
    }
    let(:gcp_nx) { described_class.new(gcp_server.strand) }
    let(:compute) { instance_double(v1::Instances::Rest::Client) }
    let(:request) { {project: "test-gcp-project", zone: "us-central1-a", instance: gcp_server.vm.name} }

    before do
      LocationCredentialGcp.create_with_id(gcp_location, project_id: "test-gcp-project",
        service_account_email: "test@test-gcp-project.iam.gserviceaccount.com", credentials_json: "{}")
      VmGcpResource.create_with_id(gcp_server.vm, location_az_id: LocationAz.create(location_id: gcp_location.id, az: "a").id)
      allow(v1::Instances::Rest::Client).to receive(:new).and_return(compute)
    end

    def instance_with(*nic_names)
      v1::Instance.new(network_interfaces: nic_names.map { v1::NetworkInterface.new(name: it) })
    end

    it "leaves a primary that answers again its Dynamic NIC, but does not go back on a deletion that was started" do
      refresh_frame(gcp_nx, new_values: {"abandonable" => true})
      sshable = gcp_nx.postgres_server.vm.sshable
      session = instance_double(Net::SSH::Connection::Session, shutdown!: nil)
      expect(sshable).to receive(:start_fresh_session).with(timeout: 2).and_return(session)
      expect(sshable).to receive(:_cmd).with(/psql/, stdin: "SELECT 1", timeout: 10, session:).and_return("1\n")
      expect(compute).to receive(:get).with(**request).and_return(instance_with("nic0", "nic0.2")).twice
      expect { gcp_nx.start }.to exit({"mechanism" => "delete_nic", "outcome" => "available"})

      refresh_frame(gcp_nx, new_values: {"nic_removal_checks" => 1})
      expect(compute).to receive(:delete_network_interface)
      expect { gcp_nx.start }.to nap(1)
    end

    it "deletes the Dynamic NIC with the strand id as request id, and reports the server fenced once it is gone" do
      expect(compute).to receive(:get).with(**request).and_return(instance_with("nic0", "nic0.2"))
      expect(compute).to receive(:delete_network_interface).with(**request, network_interface_name: "nic0.2", request_id: gcp_nx.strand.id)
      expect { gcp_nx.start }.to nap(1)
      expect(compute).to receive(:get).with(**request).and_return(instance_with("nic0"))
      expect { gcp_nx.start }.to exit({"mechanism" => "delete_nic", "outcome" => "fenced"})
    end

    it "gives up on a deletion that does not take effect, so that the next attempt uses a new request id" do
      refresh_frame(gcp_nx, new_values: {"nic_removal_checks" => 30})
      expect(compute).to receive(:get).with(**request).and_return(instance_with("nic0", "nic0.2"))
      expect(compute).not_to receive(:delete_network_interface)
      expect { gcp_nx.start }.to exit({"mechanism" => "delete_nic", "outcome" => "failed"})
    end

    it "reports the server fenced without deleting a Dynamic NIC that is gone" do
      expect(compute).to receive(:get).with(**request).and_return(instance_with("nic0"))
      expect(compute).not_to receive(:delete_network_interface)
      expect { gcp_nx.start }.to exit({"mechanism" => "delete_nic", "outcome" => "fenced"})
    end

    it "reports a failure on a Google API error" do
      expect(compute).to receive(:get).with(**request).and_raise(Google::Cloud::UnavailableError.new("boom"))
      expect { gcp_nx.start }.to exit({"mechanism" => "delete_nic", "outcome" => "failed"})
    end
  end
end
