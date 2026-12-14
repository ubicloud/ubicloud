# frozen_string_literal: true

require_relative "../../spec_helper"

RSpec.describe Clover, "vm" do
  let(:user) { create_account }

  let(:project) { project_with_default_policy(user) }

  let(:vm) do
    vm = Prog::Vm::Nexus.assemble("dummy-public key", project.id, name: "dummy-vm-1").subject
    vm.update(ephemeral_net6: "2a01:4f8:173:1ed3:aa7c::/79")
    vm.reload # without reload ephemeral_net6 is string and can't call .network
  end

  describe "unauthenticated" do
    it "cannot perform authenticated operations" do
      [
        [:get, "/project/#{project.ubid}/location/#{vm.display_location}/vm"],
        [:post, "/project/#{project.ubid}/location/#{vm.display_location}/vm/foo_name"],
        [:delete, "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.name}"],
        [:delete, "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.ubid}"],
        [:get, "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.name}"],
        [:get, "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.ubid}"],
      ].each do |method, path|
        send method, path

        expect(last_response).to have_api_error(401, "must include personal access token in Authorization header")
      end
    end
  end

  describe "authenticated" do
    before do
      login_api
    end

    describe "list" do
      it "success multiple" do
        Prog::Vm::Nexus.assemble("dummy-public key", project.id, name: "dummy-vm-2")

        get "/project/#{project.ubid}/location/#{vm.display_location}/vm"

        expect(last_response.status).to eq(200)
        parsed_body = JSON.parse(last_response.body)
        expect(parsed_body["items"].length).to eq(2)
        expect(parsed_body["count"]).to eq(2)
      end

      it "success multiple location with pagination" do
        Prog::Vm::Nexus.assemble("dummy-public key", project.id, name: "dummy-vm-2")
        Prog::Vm::Nexus.assemble("dummy-public key", project.id, name: "dummy-vm-3")
        Prog::Vm::Nexus.assemble("dummy-public key", project.id, name: "dummy-vm-4", location_id: "e0865080-9a3d-8020-a812-f5817c7afe7f")

        get "/project/#{project.ubid}/location/#{vm.display_location}/vm", {
          order_column: "name",
          start_after: "dummy-vm-1",
        }

        expect(last_response.status).to eq(200)
        parsed_body = JSON.parse(last_response.body)
        expect(parsed_body["items"].length).to eq(2)
        expect(parsed_body["count"]).to eq(3)
      end

      it "location not exist" do
        get "/project/#{project.ubid}/location/not-exist-location/vm"

        expect(last_response).to have_api_error(404, "Validation failed for following path components: location")
      end
    end

    describe "create" do
      it "success" do
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/test-vm", {
          public_key: "ssh key",
          unix_user: "ubi",
          size: "standard-2",
          boot_image: "ubuntu-jammy",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq("test-vm")
        expect(Vm.first.ip4_enabled).to be false
      end

      it "fails if project has hit spending cutoff" do
        project.update(cutoff_at: Time.now)
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/test-vm", {
          public_key: "ssh key",
          unix_user: "ubi",
          size: "standard-2",
          boot_image: "ubuntu-jammy",
        }.to_json

        expect(last_response).to have_api_error(400, "This project has been cut off from additional spending.")
        expect(Vm.count).to eq 0
      end

      it "names the colliding columns when the name is taken" do
        post "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.name}", {
          public_key: "ssh key",
        }.to_json

        message = "project_id and location_id and name is already taken"
        expect(last_response).to have_api_error(400, message, {"name" => message})
      end

      it "names every column of a colliding index whose columns all refer to other rows" do
        errors = Sequel::Model::Errors.new
        errors.add([:project_id, :location_id], "is already taken")
        expect(Prog::Vm::Nexus).to receive(:assemble).and_raise(Sequel::ValidationFailed.new(errors))
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/test-vm", {
          public_key: "ssh key",
        }.to_json

        message = "project_id and location_id is already taken"
        expect(last_response).to have_api_error(400, message, {"project_id" => message, "location_id" => message})
      end

      it "rejects the web-only machine_image field" do
        expect {
          post "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/test-vm", {
            public_key: "ssh key",
            unix_user: "ubi",
            size: "standard-2",
            machine_image: "my-image@latest",
          }.to_json
        }.to raise_error(Committee::InvalidRequest, /schema does not define properties: machine_image/)
      end

      it "rejects boot_image referencing an MI the user cannot view" do
        create_machine_image_version_metal(project_id: project.id, location_id: Location::HETZNER_FSN1_ID, name: "my-image", version: "v1", set_latest_version: true)

        other_user = create_account("other_user@example.com")
        other_user.add_project(project)
        other_pat = ApiKey.create_personal_access_token(other_user, project:)
        header "Authorization", "Bearer pat-#{other_pat.ubid}-#{other_pat.key}"
        [other_user.id, other_pat.id].each do |sid|
          AccessControlEntry.create(project_id: project.id, subject_id: sid, action_id: ActionType::NAME_MAP["Vm:create"])
          AccessControlEntry.create(project_id: project.id, subject_id: sid, action_id: ActionType::NAME_MAP["PrivateSubnet:view"])
        end

        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/test-vm", {
          public_key: "ssh key",
          unix_user: "ubi",
          size: "standard-2",
          boot_image: "my-image@latest",
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: boot_image", {"boot_image" => "Selected machine image is not available"})
        expect(Vm.count).to eq(0)
      end

      it "rejects the web MI sentinel as an invalid boot image name" do
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/test-vm", {
          public_key: "ssh key",
          unix_user: "ubi",
          size: "standard-2",
          boot_image: "__machine_image",
        }.to_json

        expect(last_response.status).to eq(400)
        expect(JSON.parse(last_response.body).dig("error", "details", "boot_image")).to include("not a valid boot image name")
        expect(Vm.count).to eq(0)
      end

      it "success with private subnet" do
        ps_id = Prog::Vnet::SubnetNexus.assemble(project.id, name: "dummy-ps-1", location_id: Location[display_name: TEST_LOCATION].id).ubid

        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/test-vm", {
          public_key: "ssh key",
          unix_user: "ubi",
          size: "standard-2",
          boot_image: "ubuntu-jammy",
          private_subnet_id: ps_id,
          ip4_enabled: true,
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq("test-vm")
        expect(Vm.first.ip4_enabled).to be true
      end

      it "success with private location tied to current project" do
        Location.where(display_name: TEST_LOCATION).update(visible: false, project_id: project.id)
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/test-vm", {
          public_key: "ssh key",
          size: "standard-2",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq("test-vm")
        expect(Vm.first.ip4_enabled).to be false
      end

      it "failure with private location tied to other project" do
        Location.where(display_name: TEST_LOCATION).update(visible: false, project_id: Project.create(name: "bad").id)
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/test-vm", {
          public_key: "ssh key",
          size: "standard-2",
        }.to_json

        expect(last_response).to have_api_error(404, "Validation failed for following path components: location", {"location" => "Given location is not a valid location. Available locations: us-east-a2"})
      end

      it "failure with invisible location" do
        Location.where(display_name: TEST_LOCATION).update(visible: false)
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/test-vm", {
          public_key: "ssh key",
          size: "standard-2",
        }.to_json

        expect(last_response).to have_api_error(404, "Validation failed for following path components: location", {"location" => "Given location is not a valid location. Available locations: us-east-a2"})
      end

      it "success with storage size" do
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/test-vm", {
          public_key: "ssh key",
          unix_user: "ubi",
          size: "standard-2",
          boot_image: "ubuntu-jammy",
          storage_size: "40",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq("test-vm")
      end

      it "boot image doesn't passed" do
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/test-vm", {
          public_key: "ssh key",
          unix_user: "ubi",
          size: "standard-2",
          ip4_enabled: true,
        }.to_json

        expect(last_response.status).to eq(200)
      end

      it "invalid boot image" do
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/test-vm", {
          public_key: "ssh key",
          unix_user: "ubi",
          size: "standard-2",
          boot_image: "invalid-boot-image",
          ip4_enabled: true,
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: boot_image", {"boot_image" => "\"invalid-boot-image\" is not a valid boot image name. Available boot image names are: [\"gpu-ubuntu-resolute\", \"gpu-ubuntu-noble\", \"ubuntu-resolute\", \"ubuntu-noble\", \"ubuntu-jammy\", \"debian-13\", \"debian-12\", \"almalinux-10\", \"almalinux-9\"], or you can use machine-image-name@version, machine-image-name@latest"})
      end

      it "invalid vm size" do
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/test-vm", {
          public_key: "ssh key",
          unix_user: "ubi",
          size: "standard-gpu-6",
          ip4_enabled: true,
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: size", {"size" => "\"standard-gpu-6\" is not a valid virtual machine size. Available sizes: [\"standard-2\", \"standard-4\", \"standard-8\", \"standard-16\", \"standard-30\", \"standard-60\", \"burstable-1\", \"burstable-2\"]"})
      end

      it "success without vm_size" do
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/test-vm", {
          public_key: "ssh key",
          unix_user: "ubi",
          boot_image: "ubuntu-jammy",
          ip4_enabled: true,
        }.to_json

        expect(last_response.status).to eq(200)
      end

      it "invalid ps id" do
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/test-vm", {
          public_key: "ssh key",
          unix_user: "ubi",
          size: "standard-2",
          boot_image: "ubuntu-jammy",
          private_subnet_id: "invalid-ubid",
          ip4_enabled: true,
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: private_subnet_id", {"private_subnet_id" => "Private subnet with the given id \"invalid-ubid\" is not found in the location \"eu-central-h1\""})
      end

      it "invalid ps id in other location" do
        ps_id = Prog::Vnet::SubnetNexus.assemble(project.id, name: "dummy-ps-1", location_id: "e0865080-9a3d-8020-a812-f5817c7afe7f").ubid
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/test-vm", {
          public_key: "ssh key",
          unix_user: "ubi",
          size: "standard-2",
          boot_image: "ubuntu-jammy",
          private_subnet_id: ps_id,
          ip4_enabled: true,
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: private_subnet_id", {"private_subnet_id" => "Private subnet with the given id \"#{ps_id}\" is not found in the location \"eu-central-h1\""})
      end

      it "invalid gpu format" do
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/test-vm", {
          public_key: "ssh key",
          unix_user: "ubi",
          size: "standard-2",
          ip4_enabled: true,
          gpu: "invalid-gpu-format",
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: gpu", {"gpu" => "gpu field must be in the format 'count:device_name'."})
      end

      it "invalid gpu count" do
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/test-vm", {
          public_key: "ssh key",
          unix_user: "ubi",
          size: "standard-2",
          ip4_enabled: true,
          gpu: "3:20b5",
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: gpu", {"gpu" => "gpu count must be one of the following: 0, 1, 2, 4, 8"})
      end

      it "feature flag not set for gpu vm" do
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/test-vm", {
          public_key: "ssh key",
          unix_user: "ubi",
          size: "standard-2",
          ip4_enabled: true,
          gpu: "1:20b5",
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: gpu", {"gpu" => "gpu not available for this project"})
      end

      it "unsupported gpu type" do
        project.set_ff_gpu_vm(true)
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/test-vm", {
          public_key: "ssh key",
          unix_user: "ubi",
          size: "standard-2",
          ip4_enabled: true,
          gpu: "1:unsupported",
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: gpu", {"gpu" => "gpu type unsupported"})
      end

      it "unsupported gpu family" do
        project.set_ff_gpu_vm(true)
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/test-vm", {
          public_key: "ssh key",
          unix_user: "ubi",
          size: "burstable-2",
          ip4_enabled: true,
          gpu: "1:20b5",
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: gpu", {"gpu" => "gpu not available for burstable vms"})
      end

      it "unspecified gpu type" do
        project.set_ff_gpu_vm(true)
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/test-vm", {
          public_key: "ssh key",
          unix_user: "ubi",
          ip4_enabled: true,
          gpu: "1:",
        }.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: gpu", {"gpu" => "gpu type must be specified when gpu count is greater than 0."})
      end
    end

    describe "with a size with gpus" do
      before do
        project.set_ff_gpu_vm(true)
        create_vm_host(location_id: Location[name: "us-west-u1-dedicated"].id, project_id: project.id)
      end

      def create_b300_vm(**params)
        post "/project/#{project.ubid}/location/us-west-u1-dedicated/vm/test-vm", {public_key: "ssh key", size: "b300-4", **params}.to_json
      end

      it "succeeds with the gpus and storage of the size, exempt from the vcpu quota" do
        create_b300_vm

        expect(last_response.status).to eq(200)
        vm = Vm.first(name: "test-vm")
        expect(vm.values.slice(:vcpus, :memory_gib)).to eq(vcpus: 96, memory_gib: 864)
        frame = vm.strand.stack.first
        expect(frame.slice("gpu_count", "gpu_device", "distinct_storage_devices")).to eq("gpu_count" => 4, "gpu_device" => "3182", "distinct_storage_devices" => true)
        expect(frame["storage_volumes"].map { it["size_gib"] }).to eq([1600] * 4)
        expect(frame["storage_volumes"].map { it["boot"] }).to eq([true, false, false, false])
      end

      it "succeeds with gpu_count and gpu_device, answering with each volume's storage size and the total" do
        create_b300_vm(gpu_count: 4, gpu_device: "3182", storage_size: 3200)

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body).slice("storage_size", "storage_size_gib")).to eq("storage_size" => 3200, "storage_size_gib" => 12800)
        expect(Vm.first(name: "test-vm").strand.stack.first.slice("gpu_count", "gpu_device")).to eq("gpu_count" => 4, "gpu_device" => "3182")
      end

      it "prefers gpu_count and gpu_device to the deprecated gpu" do
        create_b300_vm(gpu: "1:3182", gpu_count: 4, gpu_device: "3182")

        expect(last_response.status).to eq(200)
      end

      it "fails with gpu_device and no gpu_count" do
        create_b300_vm(gpu_device: "3182")

        expect(last_response).to have_api_error(400, "Validation failed for following fields: gpu_count", {"gpu_count" => "gpu_count is required with gpu_device"})
      end

      it "succeeds with the gpus of the size and the larger storage size" do
        create_b300_vm(gpu: "4:3182", storage_size: 3200)

        expect(last_response.status).to eq(200)
        expect(Vm.first(name: "test-vm").strand.stack.first["storage_volumes"].map { it["size_gib"] }).to eq([3200] * 4)
      end

      it "fails with other gpus than those of the size" do
        create_b300_vm(gpu: "1:3182")

        expect(last_response).to have_api_error(400, "Validation failed for following fields: gpu", {"gpu" => "b300-4 virtual machines have the GPUs 4:3182"})
      end

      it "fails outside dedicated locations" do
        project.set_ff_visible_locations(["us-west-u1-ps"])
        post "/project/#{project.ubid}/location/us-west-u1-ps/vm/test-vm", {public_key: "ssh key", size: "b300-4"}.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: size", {"size" => "\"b300-4\" is not a valid virtual machine size. Available sizes: #{Option::VmSizes.select { it.visible && it.arch == "x64" }.map(&:name)}"})
      end

      it "fails with the gpus of a size and a size without gpus" do
        create_b300_vm(size: "standard-60", gpu: "1:3182")

        expect(last_response).to have_api_error(400, "Validation failed for following fields: size", {"size" => "NVIDIA B300 GPUs are only available with the sizes b300-1, b300-2, b300-4, b300-8"})
      end

      it "succeeds with the gpus of a size and a size without gpus outside dedicated locations" do
        project.set_ff_visible_locations(["us-west-u1-ps"])
        post "/project/#{project.ubid}/location/us-west-u1-ps/vm/test-vm", {public_key: "ssh key", size: "standard-30", gpu: "4:3182"}.to_json

        expect(last_response.status).to eq(200)
        expect(Vm.first(name: "test-vm").strand.stack.first.slice("gpu_count", "gpu_device")).to eq("gpu_count" => 4, "gpu_device" => "3182")
      end

      it "fails with the gpus of a size and no size" do
        post "/project/#{project.ubid}/location/us-west-u1-dedicated/vm/test-vm", {public_key: "ssh key", gpu: "1:3182"}.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: size", {"size" => "NVIDIA B300 GPUs are only available with the sizes b300-1, b300-2, b300-4, b300-8"})
      end

      it "fails with another storage size" do
        create_b300_vm(storage_size: 40)

        expect(last_response).to have_api_error(400, "Validation failed for following fields: storage_size", {"storage_size" => "Storage size must be one of the following: 1600, 3200"})
      end
    end

    describe "with a size for dedicated locations without gpus" do
      before do
        create_vm_host(location_id: Location[name: "eu-west-u1-dedicated"].id, project_id: project.id)
      end

      it "succeeds in dedicated locations with one volume, exempt from the vcpu quota" do
        post "/project/#{project.ubid}/location/eu-west-u1-dedicated/vm/test-vm", {public_key: "ssh key", size: "standard-120", storage_size: 1600}.to_json

        expect(last_response.status).to eq(200)
        vm = Vm.first(name: "test-vm")
        expect(vm.values.slice(:family, :vcpus, :memory_gib)).to eq(family: "standard", vcpus: 120, memory_gib: 480)
        frame = vm.strand.stack.first
        expect(frame["storage_volumes"].map { it["size_gib"] }).to eq([1600])
        expect(frame["gpu_count"]).to eq(0)
      end

      it "fails outside dedicated locations" do
        post "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/test-vm", {public_key: "ssh key", size: "standard-120"}.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: size", {"size" => "\"standard-120\" is not a valid virtual machine size. Available sizes: #{Option::VmSizes.select { it.visible && it.arch == "x64" }.map(&:name)}"})
      end

      it "fails with another storage size" do
        post "/project/#{project.ubid}/location/eu-west-u1-dedicated/vm/test-vm", {public_key: "ssh key", size: "standard-120", storage_size: 40}.to_json

        expect(last_response).to have_api_error(400, "Validation failed for following fields: storage_size", {"storage_size" => "Storage size must be one of the following: 800, 1600"})
      end
    end

    it "succeeds with gpu count of zero" do
      post "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/test-vm", {
        public_key: "ssh key",
        unix_user: "ubi",
        size: "standard-2",
        ip4_enabled: true,
        gpu: "0:",
      }.to_json

      expect(last_response.status).to eq(200)
    end

    describe "show" do
      it "success" do
        get "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.name}"

        expect(last_response.status).to eq(200)
        body = JSON.parse(last_response.body)
        expect(body["name"]).to eq(vm.name)
        expect(body["firewalls"].map { it["path"] }).to eq(["/location/#{vm.display_location}/firewall/default-#{vm.display_location}-default"])
        expect(body["private_subnet_id"]).to eq(vm.user_nic.private_subnet.ubid)
        expect(body["subnet"]).to eq(vm.user_nic.private_subnet.name)
        expect(body["private_ipv4"]).to eq(vm.private_ipv4.to_s)
        expect(body["private_ipv6"]).to eq(vm.private_ipv6.to_s)
        expect(body).to include("gpu" => nil, "gpu_count" => 0, "gpu_device" => nil, "storage_size" => 40, "storage_size_gib" => 40)
      end

      it "success with a gpu" do
        vm_host = create_vm_host
        PciDevice.create(vm_host_id: vm_host.id, vm_id: vm.id, slot: "01:00.0", device_class: "0302", vendor: "10de", device: "20b5", iommu_group: 0)

        get "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.name}"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body).slice("gpu", "gpu_count", "gpu_device")).to eq("gpu" => "1x NVIDIA A100 80GB PCIe", "gpu_count" => 1, "gpu_device" => "20b5")
      end

      it "success without a private subnet" do
        vm = create_vm(project_id: project.id, location_id: Location[display_name: TEST_LOCATION].id)

        get "/project/#{project.ubid}/location/#{TEST_LOCATION}/vm/#{vm.name}"

        expect(last_response.status).to eq(200)
        body = JSON.parse(last_response.body)
        expect(body.slice("firewalls", "private_ipv4", "private_ipv6", "private_subnet_id", "subnet", "gpu", "storage_size")).to eq("firewalls" => [], "private_ipv4" => nil, "private_ipv6" => nil, "private_subnet_id" => nil, "subnet" => nil, "gpu" => nil, "storage_size" => nil)
      end

      it "checks the detailed part of the response against the schema" do
        expect(Serializers::Vm).to receive(:serialize_internal).and_wrap_original { |m, *args| m.call(*args).merge(undocumented: true) }

        expect {
          get "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.name}"
        }.to raise_error(Committee::InvalidResponse, /does not define properties: undocumented/)
      end

      it "checks the firewalls in the response against the schema" do
        expect(Serializers::Vm).to receive(:serialize_internal).and_wrap_original do |m, *args|
          body = m.call(*args)
          body[:firewalls] = body[:firewalls].map { it.merge(undocumented: true) }
          body
        end

        expect {
          get "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.name}"
        }.to raise_error(Committee::InvalidResponse, /does not define properties: undocumented/)
      end

      it "success ubid" do
        get "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.ubid}"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["name"]).to eq(vm.name)
      end

      it "success in a location closed to new resources" do
        vm.update(location_id: Location::HETZNER_HEL1_ID)
        get "/project/#{project.ubid}/location/eu-north-h1/vm/#{vm.name}"

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["location"]).to eq("eu-north-h1")

        post "/project/#{project.ubid}/location/eu-north-h1/vm/test-vm", {public_key: "ssh key"}.to_json

        expect(last_response).to have_api_error(404, "Validation failed for following path components: location", {"location" => "Given location is not a valid location. Available locations: eu-central-h1, us-east-a2"})
      end

      it "not found" do
        get "/project/#{project.ubid}/location/#{vm.display_location}/vm/not-exists-vm"

        expect(last_response).to have_api_error(404, "Sorry, we couldn’t find the resource you’re looking for.")
      end
    end

    describe "rename" do
      it "answers with the detailed VM" do
        post "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.name}/rename", {name: "new-name"}.to_json

        expect(last_response.status).to eq(200)
        body = JSON.parse(last_response.body)
        expect(body["name"]).to eq("new-name")
        expect(body.keys).to include("firewalls", "private_ipv4", "private_ipv6", "private_subnet_id", "subnet", "gpu")
        expect(vm.reload.name).to eq("new-name")
      end
    end

    describe "set-maintenance-window" do
      it "can set maintenance window" do
        post "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.name}/set-maintenance-window", {
          maintenance_window_start_at: "9",
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["maintenance_window_start_at"]).to eq 9
        expect(vm.reload.maintenance_window_start_at).to eq(9)

        post "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.name}/set-maintenance-window", {
          maintenance_window_start_at: nil,
        }.to_json

        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)["maintenance_window_start_at"]).to be_nil
        expect(vm.reload.maintenance_window_start_at).to be_nil

        expect do
          post "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.name}/set-maintenance-window", {
            maintenance_window_start_at: 24,
          }.to_json
        end.to raise_error(Committee::InvalidRequest, /maintenance_window_start_at 24 is more than maximum value/)
        expect(vm.reload.maintenance_window_start_at).to be_nil

        expect do
          post "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.name}/set-maintenance-window"
        end.to raise_error(Committee::InvalidRequest)
      end
    end

    describe "delete" do
      it "success" do
        delete "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.name}"

        expect(last_response.status).to eq(204)
        expect(SemSnap.new(vm.id).set?("destroy")).to be true
      end

      it "success ubid" do
        delete "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.ubid}"

        expect(last_response.status).to eq(204)
        expect(SemSnap.new(vm.id).set?("destroy")).to be true
      end

      it "not exist" do
        delete "/project/#{project.ubid}/location/#{vm.display_location}/vm/foo-name"

        expect(last_response.status).to eq(204)
        expect(SemSnap.new(vm.id).set?("destroy")).to be false
      end

      it "returns appropriate error message for accessing invalid location" do
        delete "/project/#{project.ubid}/location/us-east-a3/vm/#{vm.ubid}"

        expect(last_response.status).to eq(404)
        expect(JSON.parse(last_response.body)).to eq("error" => {"code" => 404, "details" => {"location" => "Given location is not a valid location. Available locations: eu-central-h1, us-east-a2"}, "message" => "Validation failed for following path components: location", "type" => "InvalidLocation"})
        expect(SemSnap.new(vm.id).set?("destroy")).to be false
      end

      it "returns appropriate error message for trying to create in internal location" do
        post "/project/#{project.ubid}/location/github-runners/vm/test-vm", {
          public_key: "ssh key",
        }.to_json

        expect(last_response.status).to eq(404)
        expect(JSON.parse(last_response.body)).to eq("error" => {"code" => 404, "details" => {"location" => "Given location is not a valid location. Available locations: eu-central-h1, us-east-a2"}, "message" => "Validation failed for following path components: location", "type" => "InvalidLocation"})
        expect(SemSnap.new(vm.id).set?("destroy")).to be false
      end

      it "refuses to delete a VM that is being captured as a machine image version" do
        metal = create_machine_image_version_metal
        metal.update(pinned_source_vm_id: vm.id)

        delete "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.name}"

        expect(last_response).to have_api_error(400, "Cannot delete VM while it is being captured as a machine image version")
        expect(SemSnap.new(vm.id).set?("destroy")).to be false
      end
    end

    describe "serial-log" do
      before { vm.update(vm_host_id: create_vm_host.id) }

      def rc
        RunCommand.where(vm_id: vm.id, command: "fetch_serial_log").first
      end

      it "returns a 400, not a 500, when the vm has no assigned host" do
        vm.update(vm_host_id: nil)

        get "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.name}/serial-log"

        expect(last_response).to have_api_error(400, "VM has no assigned host")
      end

      it "starts a fetch if none has been requested yet" do
        expect {
          get "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.name}/serial-log"
        }.to change { RunCommand.where(vm_id: vm.id, command: "fetch_serial_log").count }.from(0).to(1)

        expect(last_response.status).to eq(202)
        expect(JSON.parse(last_response.body)["status"]).to eq("created")
      end

      it "does not request another fetch while one is already in flight" do
        get "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.name}/serial-log"

        expect {
          get "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.name}/serial-log"
        }.not_to change { rc.id }

        expect(last_response.status).to eq(202)
      end

      it "returns 200 with the output once succeeded" do
        RunCommand.create(vm_id: vm.id, command: "fetch_serial_log", status: "succeeded", output: "log", run_at: Time.now)

        get "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.name}/serial-log"

        expect(last_response.status).to eq(200)
        body = JSON.parse(last_response.body)
        expect(body["status"]).to eq("succeeded")
        expect(body["output"]).to eq("log")
        expect(body).not_to have_key("id")
      end

      it "ignores an explicit refresh request within the cooldown" do
        RunCommand.create(vm_id: vm.id, command: "fetch_serial_log", status: "succeeded", output: "log", run_at: Time.now)

        expect {
          get "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.name}/serial-log?refresh=true"
        }.not_to change { rc.id }
      end

      it "starts a new fetch when refresh is requested and the cooldown has passed" do
        existing = RunCommand.create(vm_id: vm.id, command: "fetch_serial_log", status: "succeeded", output: "log", run_at: Time.now - 61)

        expect {
          get "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.name}/serial-log?refresh=true"
        }.to change { rc.status }.from("succeeded").to("created")

        expect(last_response.status).to eq(202)
        expect(rc.id).to eq(existing.id)
        expect(rc.output).to be_nil
      end

      it "starts a new fetch automatically once the previous result is stale, without an explicit refresh" do
        existing = RunCommand.create(vm_id: vm.id, command: "fetch_serial_log", status: "succeeded", output: "log", run_at: Time.now - 3601)

        expect {
          get "/project/#{project.ubid}/location/#{vm.display_location}/vm/#{vm.name}/serial-log"
        }.to change { rc.status }.from("succeeded").to("created")

        expect(last_response.status).to eq(202)
        expect(rc.id).to eq(existing.id)
      end
    end
  end
end
