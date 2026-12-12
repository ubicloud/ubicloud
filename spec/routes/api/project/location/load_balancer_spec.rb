# frozen_string_literal: true

require_relative "../../spec_helper"

RSpec.describe Clover, "load-balancer" do
  let(:user) { create_account }

  let(:project) { project_with_default_policy(user) }

  let(:lb) do
    ps = Prog::Vnet::SubnetNexus.assemble(project.id, name: "subnet-1", location_id: Location[display_name: TEST_LOCATION].id)
    dz = DnsZone.create(name: "test-dns-zone", project_id: project.id)
    cert = Prog::Vnet::CertNexus.assemble("test-host-name", dz.id).subject
    lb = Prog::Vnet::LoadBalancerNexus.assemble(ps.id, name: "lb-1", src_port: 80, dst_port: 8080).subject
    lb.add_cert(cert)
    lb
  end

  describe "unauthenticated" do
    it "cannot perform authenticated operations" do
      [
        [:get, "/project/#{project.ubid}/load-balancer"],
        [:post, "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/lb-1"],
        [:delete, "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}"],
        [:get, "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}"],
        [:post, "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}/attach-vm", {vm_id: "vm-1"}],
        [:post, "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}/detach-vm", {vm_id: "vm-1"}],
        [:get, "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.ubid}"],
      ].each do |method, path, body|
        send(method, path, body)

        expect(last_response).to have_api_error(401, "must include personal access token in Authorization header")
      end
    end
  end

  describe "authenticated" do
    before do
      login_api
      lb_project = Project.create(name: "default")
      allow(Config).to receive(:load_balancer_service_project_id).and_return(lb_project.id)
    end

    describe "list" do
      it "empty" do
        get "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["items"]).to eq([])
      end

      it "success single" do
        lb

        get "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["items"].length).to eq(1)
      end

      it "success multiple" do
        lb
        Prog::Vnet::LoadBalancerNexus.assemble(lb.private_subnet.id, name: "lb-2", src_port: 80, dst_port: 8080).subject

        get "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["items"].length).to eq(2)
      end
    end

    describe "id" do
      it "success" do
        get "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.ubid}"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq("lb-1")
      end

      it "not found" do
        get "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/not-found"

        expect(last_response).to have_api_error(404, "Sorry, we couldn’t find the resource you’re looking for.")
      end
    end

    describe "create" do
      it "success" do
        ps = Prog::Vnet::SubnetNexus.assemble(project.id, name: "subnet-1", location_id: Location[display_name: TEST_LOCATION].id).subject
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/lb1", {
          private_subnet_id: ps.ubid,
          stack: LoadBalancer::Stack::IPV4,
          src_port: "80", dst_port: "8080",
          health_check_endpoint: "/up", algorithm: "round_robin",
          health_check_protocol: "http",
          cert_enabled: false,
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq("lb1")
      end

      it "success without cert_enabled" do
        ps = Prog::Vnet::SubnetNexus.assemble(project.id, name: "subnet-1", location_id: Location[display_name: TEST_LOCATION].id).subject
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/lb1", {
          private_subnet_id: ps.ubid,
          stack: LoadBalancer::Stack::IPV4,
          src_port: "80", dst_port: "8080",
          health_check_endpoint: "/up", algorithm: "round_robin",
          health_check_protocol: "http",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq("lb1")
        expect(JSON.parse(last_response.body)["cert_enabled"]).to be false
      end

      it "defaults stack to dual" do
        ps = Prog::Vnet::SubnetNexus.assemble(project.id, name: "subnet-1", location_id: Location[display_name: TEST_LOCATION].id).subject
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/lb1", {
          private_subnet_id: ps.ubid,
          src_port: "80", dst_port: "8080",
          algorithm: "round_robin",
          health_check_protocol: "http",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["stack"]).to eq("dual")
        expect(LoadBalancer[name: "lb1"].stack).to eq("dual")
      end

      it "invalid private_subnet_id" do
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/lb1", {
          private_subnet_id: PrivateSubnet.generate_ubid.to_s,
          stack: LoadBalancer::Stack::IPV6,
          src_port: "80", dst_port: "8080",
          health_check_endpoint: "/up", algorithm: "round_robin",
          health_check_protocol: "http",
          cert_enabled: false,
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: private_subnet_id")
      end

      it "fails for a health check endpoint that does not start with a slash" do
        ps = Prog::Vnet::SubnetNexus.assemble(project.id, name: "subnet-1", location_id: Location[display_name: TEST_LOCATION].id).subject
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/lb1", {
          private_subnet_id: ps.ubid,
          stack: LoadBalancer::Stack::IPV4,
          src_port: "80", dst_port: "8080",
          health_check_endpoint: "@127.0.0.1:22/x", algorithm: "round_robin",
          health_check_protocol: "http",
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: health_check_endpoint", {"health_check_endpoint" => "Health check endpoint must be a valid URL path starting with /"})
        expect(LoadBalancer.count).to eq(0)
      end

      it "refuses a private subnet in another location" do
        ps = Prog::Vnet::SubnetNexus.assemble(project.id, name: "subnet-1", location_id: Location::HETZNER_HEL1_ID).subject
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/lb1", {
          private_subnet_id: ps.ubid,
          src_port: "80", dst_port: "8080",
          algorithm: "round_robin",
          health_check_protocol: "http",
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: private_subnet_id", {"private_subnet_id" => "Private subnet not found"})
        expect(LoadBalancer[name: "lb1"]).to be_nil
      end

      it "refuses a name used by a load balancer on another subnet in the same location" do
        lb
        ps = Prog::Vnet::SubnetNexus.assemble(project.id, name: "subnet-2", location_id: Location[display_name: TEST_LOCATION].id).subject
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/lb-1", {
          private_subnet_id: ps.ubid,
          src_port: "80", dst_port: "8080",
          algorithm: "round_robin",
          health_check_protocol: "http",
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: name", {"name" => "Load balancer with this name already exists in this location"})
        expect(LoadBalancer.where(name: "lb-1").count).to eq(1)
      end

      it "allows the name of a load balancer in another location" do
        lb
        location = Location[Location::LEASEWEB_WDC02_ID]
        ps = Prog::Vnet::SubnetNexus.assemble(project.id, name: "subnet-2", location_id: location.id).subject
        post "/project/#{project.ubid}/location/#{location.display_name}/load-balancer/lb-1", {
          private_subnet_id: ps.ubid,
          src_port: "80", dst_port: "8080",
          algorithm: "round_robin",
          health_check_protocol: "http",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["location"]).to eq(location.display_name)
        expect(LoadBalancer.where(name: "lb-1").count).to eq(2)
      end
    end

    describe "delete" do
      it "success" do
        delete "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}"

        expect(last_response.status).to eq(204)
      end
    end

    describe "get" do
      it "success" do
        get "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq("lb-1")
      end

      it "success with an attached vm" do
        vm = create_vm(project_id: project.id)
        lb.add_vm(vm)

        get "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}"

        expect(last_response.status).to eq(200)
        body = JSON.parse(last_response.body)
        expect(body["private_subnet_id"]).to eq(lb.private_subnet.ubid)
        expect(body["subnet"]).to eq("subnet-1")
        expect(body["vms"]).to eq([vm.ubid])
        expect(body.slice("location", "stack", "cert_enabled")).to eq("location" => TEST_LOCATION, "stack" => "dual", "cert_enabled" => false)
      end

      it "checks the detailed part of the response against the schema" do
        expect(Serializers::LoadBalancer).to receive(:serialize_internal).and_wrap_original { |m, *args| m.call(*args).merge(undocumented: true) }

        expect {
          get "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}"
        }.to raise_error(Committee::InvalidResponse, /does not define properties: undocumented/)
      end

      it "checks that the vms in the response are unique" do
        vm = create_vm(project_id: project.id)
        expect(Serializers::LoadBalancer).to receive(:serialize_internal).and_wrap_original { |m, *args| m.call(*args).merge(vms: [vm.ubid, vm.ubid]) }

        expect {
          get "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}"
        }.to raise_error(Committee::InvalidResponse, /contains duplicate items/)
      end

      it "not found" do
        get "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/invalid"

        expect(last_response).to have_api_error(404, "Sorry, we couldn’t find the resource you’re looking for.")
      end
    end

    describe "rename" do
      it "answers with the detailed load balancer" do
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}/rename", {name: "new-name"}.to_json

        expect(last_response.status).to eq(200)
        body = JSON.parse(last_response.body)
        expect(body["name"]).to eq("new-name")
        expect(body["private_subnet_id"]).to eq(lb.private_subnet.ubid)
        expect(body["subnet"]).to eq("subnet-1")
        expect(body["vms"]).to eq([])
        expect(lb.reload.name).to eq("new-name")
      end
    end

    describe "update" do
      let(:vm) {
        nic = Nic.create(name: "nic-1", private_subnet_id: lb.private_subnet.id, mac: "00:00:00:00:00:01", private_ipv4: "1.1.1.1", private_ipv6: "2001:db8::1", state: "active")
        vm = create_vm
        nic.update(vm_id: vm.id)
        vm.update(project_id: project.id)
        vm
      }

      it "success" do
        patch "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}", {
          src_port: "80", dst_port: "8080",
          health_check_endpoint: "/up", algorithm: "round_robin", vms: [], cert_enabled: true,
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq("lb-1")
      end

      it "fails for a health check endpoint with a URL glob" do
        patch "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}", {
          src_port: "80", dst_port: "8080",
          health_check_endpoint: "/up?[1-999999999]", algorithm: "round_robin", vms: [], cert_enabled: false,
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: health_check_endpoint")
        expect(lb.reload.health_check_endpoint).to eq("/up")
      end

      it "not found" do
        patch "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/invalid", {
          src_port: "80", dst_port: "8080",
          health_check_endpoint: "/up", algorithm: "round_robin", vms: [], cert_enabled: false,
        }.to_json

        expect(last_response).to have_api_error(404, "Sorry, we couldn’t find the resource you’re looking for.")
      end

      it "missing required parameters" do
        expect do
          patch "/project/#{project.ubid}/location/#{lb.private_subnet.display_location}/load-balancer/#{lb.name}", {}.to_json
        end.to raise_error(Committee::InvalidRequest, /missing required parameters: algorithm, dst_port, health_check_endpoint, src_port, vms/)
      end

      it "refuses an algorithm the spec does not list" do
        expect do
          patch "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}", {
            src_port: "80", dst_port: "8080", health_check_endpoint: "/up", algorithm: "bad", vms: [],
          }.to_json
        end.to raise_error(Committee::InvalidRequest, /"bad" isn't part of the enum/)
      end

      it "updates vms and switches cert enabled off" do
        lb.update(cert_enabled: true)
        patch "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}", {
          src_port: "80", dst_port: "8080", health_check_endpoint: "/up", algorithm: "round_robin", vms: [vm.ubid], cert_enabled: false,
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["vms"]).to eq([vm.ubid])
        expect(lb.reload.cert_enabled).to be_falsey
      end

      it "keeps cert_enabled when it is absent or null" do
        lb.update(cert_enabled: true)
        body = {src_port: "80", dst_port: "8080", health_check_endpoint: "/up", algorithm: "round_robin", vms: []}

        patch "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}", body.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["cert_enabled"]).to be true
        expect(lb.reload.cert_enabled).to be true

        patch "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}", body.merge(cert_enabled: nil).to_json

        expect(last_response.status).to eq(200)
        expect(lb.reload.cert_enabled).to be true
      end

      it "attaches several vms in one request" do
        vm2 = create_vm(project_id: project.id, name: "test-vm-2")
        Nic.create(name: "nic-2", private_subnet_id: lb.private_subnet.id, mac: "00:00:00:00:00:02", private_ipv4: "1.1.1.2", private_ipv6: "2001:db8::2", state: "active", vm_id: vm2.id)
        lb.update(cert_enabled: true)

        patch "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}", {
          src_port: "80", dst_port: "8080", health_check_endpoint: "/up", algorithm: "round_robin", vms: [vm.ubid, vm2.ubid],
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["vms"]).to contain_exactly(vm.ubid, vm2.ubid)
        expect(lb.reload.vms.map(&:id)).to contain_exactly(vm.id, vm2.id)
        expect(lb.vm_ports.count).to eq(4)
        expect(Strand.where(prog: "Vnet::CertServer", label: "setup_cert_server").select_map(:stack).map { it[0]["vm_id"] }).to contain_exactly(vm.id, vm2.id)
      end

      it "detaches several vms in one request" do
        vm2 = create_vm(project_id: project.id, name: "test-vm-2")
        lb.update(cert_enabled: true)
        lb.add_vm(vm)
        lb.add_vm(vm2)

        patch "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}", {
          src_port: "80", dst_port: "8080", health_check_endpoint: "/up", algorithm: "round_robin", vms: [],
        }.to_json

        expect(last_response.status).to eq(200)
        expect(lb.reload.vms).to be_empty
        expect(lb.vm_ports).to be_empty
        expect(Strand.where(prog: "Vnet::CertServer", label: "remove_cert_server").select_map(:stack).map { it[0]["vm_id"] }).to contain_exactly(vm.id, vm2.id)
      end

      it "detaches vms" do
        lb.add_vm(vm)

        patch "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}", {
          src_port: "80", dst_port: "8080", health_check_endpoint: "/up", algorithm: "round_robin", vms: [],
          cert_enabled: true,
        }.to_json

        expect(last_response.status).to eq(200)
        expect(lb.reload.vms.count).to eq(0)
        expect(JSON.parse(last_response.body)["vms"]).to eq([])
        expect(lb.reload.cert_enabled).to be true
      end

      it "invalid vm" do
        patch "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}", {
          src_port: "80", dst_port: "80", health_check_endpoint: "/up", algorithm: "round_robin", vms: ["invalid"], cert_enabled: false,
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: vms")
      end

      it "vm already attached to a different load balancer" do
        lb2 = Prog::Vnet::LoadBalancerNexus.assemble(lb.private_subnet.id, name: "lb-2", src_port: 80, dst_port: 8080).subject
        dz = DnsZone.create(name: "test-dns-zone2", project_id: lb2.private_subnet.project_id)
        cert = Prog::Vnet::CertNexus.assemble("test-host-name", dz.id).subject
        lb2.add_cert(cert)
        lb2.add_vm(vm)

        patch "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}", {
          src_port: "80", dst_port: "8080", health_check_endpoint: "/up", algorithm: "round_robin", vms: [vm.ubid], cert_enabled: false,
        }.to_json

        expect(last_response).to have_api_error(400)
      end

      it "names the vm that another request attached after the check" do
        vm2 = create_vm(project_id: project.id, name: "test-vm-2")
        Nic.create(name: "nic-2", private_subnet_id: lb.private_subnet.id, mac: "00:00:00:00:00:02", private_ipv4: "1.1.1.2", private_ipv6: "2001:db8::2", state: "active", vm_id: vm2.id)
        lb2 = Prog::Vnet::LoadBalancerNexus.assemble(lb.private_subnet.id, name: "lb-2", src_port: 80, dst_port: 8080).subject
        calls = 0
        expect(LoadBalancerVm).to receive(:generate_uuid).twice.and_wrap_original do |m|
          LoadBalancerVm.dataset.insert(id: m.call, load_balancer_id: lb2.id, vm_id: vm.id) if (calls += 1) == 1
          m.call
        end

        patch "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}", {
          src_port: "80", dst_port: "8080", health_check_endpoint: "/up", algorithm: "round_robin", vms: [vm.ubid, vm2.ubid], cert_enabled: false,
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: vms", {"vms" => "VM #{vm.ubid} is already attached to a load balancer"})
        expect(lb.reload.vms).to be_empty
      end

      it "vm already attached to the same load balancer" do
        lb.add_vm(vm)

        patch "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}", {
          src_port: "80", dst_port: "8080", health_check_endpoint: "/up", algorithm: "round_robin", vms: [vm.ubid], cert_enabled: false,
        }.to_json

        expect(last_response.status).to eq(200)
      end
    end

    describe "attach-vm" do
      let(:vm) {
        nic = Nic.create(name: "nic-1", private_subnet_id: lb.private_subnet.id, mac: "00:00:00:00:00:01", private_ipv4: "1.1.1.1", private_ipv6: "2001:db8::1", state: "active")
        vm = create_vm
        nic.update(vm_id: vm.id)
        vm
      }

      it "success" do
        vm.update(project_id: project.id, ip4_enabled: true)
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}/attach-vm", {vm_id: vm.ubid}.to_json

        expect(last_response.status).to eq(200)
      end

      it "fails for vm without ip4 when lb has ipv4 enabled" do
        vm.update(project_id: project.id)
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}/attach-vm", {vm_id: vm.ubid}.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: vm_id")
      end

      it "success for vm without ip4 when lb is ipv6 only" do
        lb.update(stack: "ipv6")
        vm.update(project_id: project.id)
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}/attach-vm", {vm_id: vm.ubid}.to_json

        expect(last_response.status).to eq(200)
      end

      it "fails for vm that another request attached after the check" do
        vm.update(project_id: project.id, ip4_enabled: true)
        lb2 = Prog::Vnet::LoadBalancerNexus.assemble(lb.private_subnet.id, name: "lb-2", src_port: 80, dst_port: 8080).subject
        expect(LoadBalancerVm).to receive(:generate_uuid).and_wrap_original do |m|
          LoadBalancerVm.dataset.insert(id: m.call, load_balancer_id: lb2.id, vm_id: vm.id)
          m.call
        end
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}/attach-vm", {vm_id: vm.ubid}.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: vm_id", {"vm_id" => "VM is already attached to a load balancer"})
        expect(lb.reload.vms).to be_empty
      end

      it "not existing vm" do
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}/attach-vm", {vm_id: "invalid"}.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: vm_id")
      end

      it "fails for vm in different location" do
        vm.update(location_id: Location::HETZNER_HEL1_ID)
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}/attach-vm", {vm_id: vm.ubid}.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: vm_id")
      end
    end

    describe "detach-vm" do
      let(:vm) {
        nic = Nic.create(name: "nic-1", private_subnet_id: lb.private_subnet.id, mac: "00:00:00:00:00:01", private_ipv4: "1.1.1.1", private_ipv6: "2001:db8::1", state: "active")
        vm = create_vm
        nic.update(vm_id: vm.id)
        vm
      }

      it "success" do
        vm.update(project_id: project.id)
        lb.add_vm(vm)

        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}/detach-vm", {vm_id: vm.ubid}.to_json

        expect(last_response.status).to eq(200)
      end

      it "not existing vm" do
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/load-balancer/#{lb.name}/detach-vm", {vm_id: "invalid"}.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: vm_id")
      end
    end
  end
end
