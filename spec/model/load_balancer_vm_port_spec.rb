# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe LoadBalancerVmPort do
  subject(:lb_vm_port) {
    dz = DnsZone.create(name: "test-dns-zone", project_id: prj.id)
    cert = Prog::Vnet::CertNexus.assemble("test-host-name", dz.id).subject
    lb = Prog::Vnet::LoadBalancerNexus.assemble_with_multiple_ports(private_subnet.id, name: "test-lb", ports: [[80, 8080]]).subject
    lb.add_cert(cert)
    lb.add_vm(vm)
    lb.vm_ports.find { |vm_port| vm_port.stack == "ipv4" }
  }

  let(:private_subnet) {
    Prog::Vnet::SubnetNexus.assemble(prj.id, name: "test-ps", ipv4_range: "192.168.1.0/24").subject
  }

  let(:vm) {
    nic = Prog::Vnet::NicNexus.assemble(private_subnet.id, name: "test-vm-nic", ipv4_addr: "192.168.1.1").subject
    Prog::Vm::Nexus.assemble("pub key", prj.id, name: "test-vm", private_subnet_id: private_subnet.id, nic_id: nic.id).subject
  }

  let(:prj) {
    Project.create(name: "test-prj")
  }

  describe "#page_on_sshable_failure?" do
    let(:vm_host) { create_vm_host }
    let(:host_strand) { Strand.create_with_id(vm_host, prog: "Vm::HostNexus", label: "wait") }

    before do
      host_strand
      vm.update(vm_host_id: vm_host.id)
    end

    it "returns true if the host of the vm pages on ssh failure" do
      expect(lb_vm_port.page_on_sshable_failure?).to be true
    end

    it "returns false if the host of the vm is in the unavailable label" do
      host_strand.update(label: "unavailable")
      expect(lb_vm_port.page_on_sshable_failure?).to be false
    end
  end

  describe "#health_probe" do
    let(:vmh) {
      session = create_mock_sshable(start_fresh_session: "session")
      instance_double(VmHost, sshable: session)
    }

    before do
      allow(lb_vm_port.load_balancer_vm.vm).to receive_messages(vm_host: vmh, ephemeral_net6: NetAddr::IPv6Net.parse("2a01:4f8:10a:128b:814c::/79"))
      lb_vm_port.update(state: "up")
    end

    describe "#init_health_monitor_session" do
      it "returns a hash with an ssh_session" do
        expect(lb_vm_port.init_health_monitor_session).to eq({ssh_session: "session"})
      end
    end

    describe "health_check_cmd" do
      it "returns the correct command" do
        lb = lb_vm_port.load_balancer_port.load_balancer
        lb.update(health_check_protocol: "http")
        expect(lb_vm_port.health_check_cmd(:ipv4)).to eq(["sudo ip netns exec :vm_name curl --globoff --disallow-username-in-url --insecure --resolve :address --max-time :timeout --silent --output /dev/null --write-out '%{http_code}' :health_check_url",
          {address: "#{lb.hostname}:8080:192.168.1.1",
           dst_port: 8080,
           health_check_url: "http://#{lb.hostname}:8080/up",
           timeout: 15,
           vm_name: vm.inhost_name}])
        expect(lb_vm_port.health_check_cmd(:ipv6)).to eq(["sudo ip netns exec :vm_name curl --globoff --disallow-username-in-url --insecure --resolve :address --max-time :timeout --silent --output /dev/null --write-out '%{http_code}' :health_check_url",
          {address: "#{lb.hostname}:8080:[2a01:4f8:10a:128b:814c::2]",
           dst_port: 8080,
           health_check_url: "http://#{lb.hostname}:8080/up",
           timeout: 15,
           vm_name: vm.inhost_name}])

        lb.update(health_check_protocol: "tcp")
        expect(lb_vm_port.health_check_cmd(:ipv4)).to eq(["sudo ip netns exec :vm_name nc -z -w :timeout :address :dst_port >/dev/null 2>&1 && echo 200 || echo 400",
          {address: "192.168.1.1", dst_port: 8080, timeout: 15, vm_name: vm.inhost_name}])
        expect(lb_vm_port.health_check_cmd(:ipv6)).to eq(["sudo ip netns exec :vm_name nc -z -w :timeout :address :dst_port >/dev/null 2>&1 && echo 200 || echo 400",
          {address: "2a01:4f8:10a:128b:814c::2",
           dst_port: 8080,
           timeout: 15,
           vm_name: vm.inhost_name}])

        lb.update(health_check_protocol: "https")
        expect(lb_vm_port.health_check_cmd(:ipv4)).to eq(["sudo ip netns exec :vm_name curl --globoff --disallow-username-in-url --insecure --resolve :address --max-time :timeout --silent --output /dev/null --write-out '%{http_code}' :health_check_url",
          {address: "#{lb.hostname}:8080:192.168.1.1",
           dst_port: 8080,
           health_check_url: "https://#{lb.hostname}:8080/up",
           timeout: 15,
           vm_name: vm.inhost_name}])
        expect(lb_vm_port.health_check_cmd(:ipv6)).to eq(["sudo ip netns exec :vm_name curl --globoff --disallow-username-in-url --insecure --resolve :address --max-time :timeout --silent --output /dev/null --write-out '%{http_code}' :health_check_url",
          {address: "#{lb.hostname}:8080:[2a01:4f8:10a:128b:814c::2]",
           dst_port: 8080,
           health_check_url: "https://#{lb.hostname}:8080/up",
           timeout: 15,
           vm_name: vm.inhost_name}])
      end
    end

    describe "#check_probe" do
      let(:session) {
        {ssh_session: Net::SSH::Connection::Session.allocate}
      }

      it "raises an exception if health check type is not valid" do
        expect { lb_vm_port.check_probe(nil, :invalid) }.to raise_error("Invalid type: invalid")
      end

      it "raises an exception if health check type is ipv4 but the load balancer is not ipv4 enabled" do
        lb_vm_port.load_balancer_port.load_balancer.update(stack: "ipv6")
        expect { lb_vm_port.check_probe(nil, :ipv4) }.to raise_error("This entity should not exist: #{lb_vm_port.ubid}")
      end

      it "raises an exception if health check type is ipv6 but the load balancer is not ipv6 enabled" do
        lb_vm_port.load_balancer_port.load_balancer.update(stack: "ipv4")
        expect { lb_vm_port.check_probe(nil, :ipv6) }.to raise_error("This entity should not exist: #{lb_vm_port.ubid}")
      end

      [IOError.new("closed stream"), Errno::ECONNRESET.new("recvfrom(2)")].each do |ex|
        it "reraises the exception for exception class: #{ex.class}" do
          expect(lb_vm_port).to receive(:health_check_cmd).and_return("healthcheck command").at_least(:once)
          expect(session[:ssh_session]).to receive(:_exec!).with("healthcheck command").and_raise(ex)
          expect { lb_vm_port.check_probe(session, :ipv4) }.to raise_error(ex)
        end
      end

      ["ipv4", "ipv6"].each do |stack|
        it "runs the health check command and returns the result for #{stack}" do
          expect(lb_vm_port).to receive(:health_check_cmd).with(stack.to_sym).and_return("healthcheck command #{stack}".freeze).at_least(:once)
          expect(session[:ssh_session]).to receive(:_exec!).with("healthcheck command #{stack}").and_return("200").at_least(:once)

          expect(lb_vm_port.check_probe(session, stack.to_sym)).to eq("up")
        end
      end

      it "returns down if the health check command raises an exception" do
        expect(lb_vm_port).to receive(:health_check_cmd).and_return("healthcheck command").at_least(:once)
        expect(session[:ssh_session]).to receive(:_exec!).with("healthcheck command").and_raise("error").at_least(:once)
        expect(lb_vm_port.check_probe(session, :ipv4)).to eq("down")
      end

      it "returns down if the health check command doesn't return 200" do
        expect(lb_vm_port).to receive(:health_check_cmd).and_return("healthcheck command").at_least(:once)
        expect(session[:ssh_session]).to receive(:_exec!).with("healthcheck command").and_return("400").at_least(:once)
        expect(lb_vm_port.check_probe(session, :ipv4)).to eq("down")
      end
    end

    describe "#check_pulse" do
      let(:session) {
        {ssh_session: Sshable.new}
      }

      it "doesn't perform update if the state is up and the pulse is also up" do
        lb_vm_port.update(state: "up")
        expect(lb_vm_port).to receive(:check_probe).with(session, :ipv4).and_return("up")
        expect(lb_vm_port).not_to receive(:update)
        expect(lb_vm_port.load_balancer_port.load_balancer).not_to receive(:incr_update_load_balancer)
        expect(lb_vm_port.check_pulse(session:, previous_pulse: {reading: "up", reading_rpt: 1, reading_chg: Time.utc(2025, 1, 28, 12, 15, 10, 49434)})).to eq({reading: "up", reading_rpt: 2, reading_chg: Time.utc(2025, 1, 28, 12, 15, 10, 49434)})
      end

      it "doesn't perform update if the state is up, the pulse is down, but the reading repeat is below the threshold" do
        lb_vm_port.update(state: "up")
        expect(lb_vm_port).to receive(:check_probe).with(session, :ipv4).and_return("down")
        expect(lb_vm_port).not_to receive(:update)
        expect(lb_vm_port.load_balancer_port.load_balancer).not_to receive(:incr_update_load_balancer)
        expect(Time).to receive(:now).and_return(Time.utc(2025, 1, 28, 12, 15, 20, 49434)).at_least(:once)
        expect(lb_vm_port.check_pulse(session:, previous_pulse: {reading: "up", reading_rpt: 1, reading_chg: Time.utc(2025, 1, 28, 12, 15, 10, 49434)})).to eq({reading: "down", reading_rpt: 1, reading_chg: Time.utc(2025, 1, 28, 12, 15, 20, 49434)})
      end

      it "doesn't perform update if the state is up, the pulse is down, but the reading count is above the threshold but the reading change is too recent" do
        lb_vm_port.update(state: "up")
        lb_vm_port.load_balancer_port.load_balancer.update(health_check_down_threshold: 3)
        lb_vm_port.load_balancer_port.load_balancer.update(health_check_interval: 30)
        expect(lb_vm_port).to receive(:check_probe).with(session, :ipv4).and_return("down")
        expect(lb_vm_port).not_to receive(:update)
        expect(lb_vm_port.load_balancer_port.load_balancer).not_to receive(:incr_update_load_balancer)
        expect(Time).to receive(:now).and_return(Time.utc(2025, 1, 28, 12, 15, 20, 49434)).at_least(:once)
        expect(lb_vm_port.check_pulse(session:, previous_pulse: {reading: "down", reading_rpt: 4, reading_chg: Time.utc(2025, 1, 28, 12, 15, 10, 49434)})).to eq({reading: "down", reading_rpt: 5, reading_chg: Time.utc(2025, 1, 28, 12, 15, 10, 49434)})
      end

      it "doesn't perform update if the state is up, the pulse is up, but the reading count is above the threshold but the reading didn't change recently but the load balancer is set to update" do
        lb_vm_port.update(state: "up")
        lb_vm_port.load_balancer_port.load_balancer.update(health_check_down_threshold: 3)
        lb_vm_port.load_balancer_port.load_balancer.update(health_check_interval: 30)
        expect(lb_vm_port).to receive(:check_probe).with(session, :ipv4).and_return("down")
        expect(lb_vm_port).not_to receive(:update)
        expect(Time).to receive(:now).and_return(Time.utc(2025, 1, 28, 12, 15, 50, 49434)).at_least(:once)
        lb_vm_port.load_balancer_port.load_balancer.incr_update_load_balancer
        expect(lb_vm_port.check_pulse(session:, previous_pulse: {reading: "down", reading_rpt: 4, reading_chg: Time.utc(2025, 1, 28, 12, 15, 10, 49434)})).to eq({reading: "down", reading_rpt: 5, reading_chg: Time.utc(2025, 1, 28, 12, 15, 10, 49434)})
      end

      it "performs update if the state is down, the pulse is up, the reading count is above the threshold and the reading didn't change recently and the load balancer is not set to update" do
        lb_vm_port.update(state: "up")
        lb_vm_port.load_balancer_port.load_balancer.update(health_check_down_threshold: 3)
        lb_vm_port.load_balancer_port.load_balancer.update(health_check_interval: 30)
        expect(lb_vm_port).to receive(:check_probe).with(session, :ipv4).and_return("down")
        expect(lb_vm_port).to receive(:update).with(state: "down")
        expect(lb_vm_port.load_balancer_port.load_balancer).to receive(:incr_update_load_balancer)
        expect(Time).to receive(:now).and_return(Time.utc(2025, 1, 28, 12, 15, 50, 49434)).at_least(:once)
        expect(lb_vm_port.check_pulse(session:, previous_pulse: {reading: "down", reading_rpt: 4, reading_chg: Time.utc(2025, 1, 28, 12, 15, 10, 49434)})).to eq({reading: "down", reading_rpt: 5, reading_chg: Time.utc(2025, 1, 28, 12, 15, 10, 49434)})
      end

      it "doesn't perform update if the state is down and the pulse is also down" do
        lb_vm_port.update(state: "down")
        expect(lb_vm_port).to receive(:check_probe).with(session, :ipv4).and_return("down")
        expect(lb_vm_port).not_to receive(:update)
        expect(lb_vm_port.load_balancer_port.load_balancer).not_to receive(:incr_update_load_balancer)
        expect(lb_vm_port.check_pulse(session:, previous_pulse: {reading: "down", reading_rpt: 1, reading_chg: Time.utc(2025, 1, 28, 12, 15, 10, 49434)})).to eq({reading: "down", reading_rpt: 2, reading_chg: Time.utc(2025, 1, 28, 12, 15, 10, 49434)})
      end

      it "doesn't perform update if the state is down, the pulse is up, but the reading repeat is below the threshold" do
        lb_vm_port.update(state: "down")
        expect(lb_vm_port).to receive(:check_probe).with(session, :ipv4).and_return("up")
        expect(lb_vm_port).not_to receive(:update)
        expect(lb_vm_port.load_balancer_port.load_balancer).not_to receive(:incr_update_load_balancer)
        expect(Time).to receive(:now).and_return(Time.utc(2025, 1, 28, 12, 15, 20, 49434)).at_least(:once)
        expect(lb_vm_port.check_pulse(session:, previous_pulse: {reading: "down", reading_rpt: 1, reading_chg: Time.utc(2025, 1, 28, 12, 15, 10, 49434)})).to eq({reading: "up", reading_rpt: 1, reading_chg: Time.utc(2025, 1, 28, 12, 15, 20, 49434)})
      end

      it "doesn't perform update if the state is down, the pulse is up, but the reading count is above the threshold and the reading change is too recent" do
        lb_vm_port.update(state: "down", stack: "ipv4")
        lb_vm_port.load_balancer_port.load_balancer.update(health_check_down_threshold: 3)
        lb_vm_port.load_balancer_port.load_balancer.update(health_check_interval: 30)
        expect(lb_vm_port).to receive(:check_probe).with(session, :ipv4).and_return("up")
        expect(lb_vm_port).not_to receive(:update)
        expect(lb_vm_port.load_balancer_port.load_balancer).not_to receive(:incr_update_load_balancer)
        expect(Time).to receive(:now).and_return(Time.utc(2025, 1, 28, 12, 15, 20, 49434)).at_least(:once)
        expect(lb_vm_port.check_pulse(session:, previous_pulse: {reading: "up", reading_rpt: 4, reading_chg: Time.utc(2025, 1, 28, 12, 15, 10, 49434)})).to eq({reading: "up", reading_rpt: 5, reading_chg: Time.utc(2025, 1, 28, 12, 15, 10, 49434)})
      end

      it "doesn't perform update if the state is down, the pulse is up, the reading count is above the threshold and the reading change is too recent and the load balancer is set to update" do
        lb_vm_port.update(state: "down")
        lb_vm_port.load_balancer_port.load_balancer.update(health_check_down_threshold: 3)
        lb_vm_port.load_balancer_port.load_balancer.update(health_check_interval: 30)
        expect(lb_vm_port).to receive(:check_probe).with(session, :ipv4).and_return("up")
        expect(lb_vm_port).not_to receive(:update)
        expect(Time).to receive(:now).and_return(Time.utc(2025, 1, 28, 12, 15, 50, 49434)).at_least(:once)
        lb_vm_port.load_balancer_port.load_balancer.incr_update_load_balancer
        expect(lb_vm_port.check_pulse(session:, previous_pulse: {reading: "up", reading_rpt: 4, reading_chg: Time.utc(2025, 1, 28, 12, 15, 10, 49434)})).to eq({reading: "up", reading_rpt: 5, reading_chg: Time.utc(2025, 1, 28, 12, 15, 10, 49434)})
      end

      it "performs update if the state is down, the pulse is up, the reading count is above the threshold and the reading change is too recent and the load balancer is not set to update" do
        lb_vm_port.update(state: "down")
        lb_vm_port.load_balancer_port.load_balancer.update(health_check_down_threshold: 3)
        lb_vm_port.load_balancer_port.load_balancer.update(health_check_interval: 30)
        expect(lb_vm_port).to receive(:check_probe).with(session, :ipv4).and_return("up")
        expect(lb_vm_port).to receive(:update).with(state: "up")
        expect(lb_vm_port.load_balancer_port.load_balancer).to receive(:incr_update_load_balancer)
        expect(Time).to receive(:now).and_return(Time.utc(2025, 1, 28, 12, 15, 50, 49434)).at_least(:once)
        expect(lb_vm_port.check_pulse(session:, previous_pulse: {reading: "up", reading_rpt: 4, reading_chg: Time.utc(2025, 1, 28, 12, 15, 10, 49434)})).to eq({reading: "up", reading_rpt: 5, reading_chg: Time.utc(2025, 1, 28, 12, 15, 10, 49434)})
      end
    end
  end
end
