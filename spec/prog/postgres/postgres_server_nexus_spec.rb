# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Prog::Postgres::PostgresServerNexus do
  subject(:nx) { described_class.new(st) }

  let(:project) { Project.create(name: "test-project") }
  let(:postgres_resource) { create_postgres_resource(project:, location_id:) }
  let(:postgres_timeline) { create_postgres_timeline(location_id:) }
  let(:postgres_server) { create_postgres_server(resource: postgres_resource, timeline: postgres_timeline) }
  let(:st) { postgres_server.strand }
  let(:server) { nx.postgres_server }
  let(:sshable) { server.vm.sshable }
  let(:service_project) { Project.create(name: "postgres-service-project") }
  let(:location_id) { Location::HETZNER_FSN1_ID }

  let(:private_subnet) {
    PrivateSubnet.create(
      name: "pg-subnet", project:, location_id:,
      net4: "172.0.0.0/26", net6: "fdfa:b5aa:14a3:4a3d::/64",
    )
  }

  before do
    allow(Config).to receive(:postgres_service_project_id).and_return(service_project.id)
  end

  describe ".assemble" do
    let(:postgres_server) { nil }
    let(:user_project) { Project.create(name: "default") }
    let(:firewall) {
      Firewall.create(name: "#{postgres_resource.ubid}-internal-firewall", location_id: Location::HETZNER_FSN1_ID, project_id: Config.postgres_service_project_id)
    }
    let(:aws_location) {
      loc = Location.create(
        name: "us-west-2",
        display_name: "aws-us-west-2",
        ui_name: "aws-us-west-2",
        visible: true,
        provider: "aws",
        project: user_project,
      )
      LocationCredentialAws.create(
        access_key: "access-key-id",
        secret_key: "secret-access-key",
      ) { it.id = loc.id }
      LocationAz.create(location_id: loc.id, az: "a", zone_id: "usw2-az1")
      loc
    }
    let(:postgres_resource) {
      create_postgres_resource(project: user_project, location_id:)
    }

    it "creates postgres server and vm with sshable" do
      postgres_timeline = create_postgres_timeline(location_id:)
      firewall

      st = described_class.assemble(resource_id: postgres_resource.id, timeline_id: postgres_timeline.id, timeline_access: "push", is_representative: true)
      postgres_server = st.subject
      expect(postgres_server).not_to be_nil
      expect(postgres_server.display_state).to eq("creating")
      expect(postgres_server.vm).not_to be_nil
      expect(postgres_server.vm.sshable).not_to be_nil
      expect(postgres_server.vm.vm_storage_volumes.map(&:track_written)).to eq([false, false])
      expect(postgres_server.vm.strand.stack[0]["waiting_strand_id"]).to eq([postgres_server.id, postgres_resource.id])

      st = described_class.assemble(resource_id: postgres_resource.id, timeline_id: postgres_timeline.id, timeline_access: "push")
      expect(st.subject.synchronization_status).to eq("catching_up")
      expect(st.subject.vm.strand.stack[0]["waiting_strand_id"]).to eq(st.id)
    end

    it "stamps the resource's image family on the new server and threads it into the boot image name" do
      postgres_resource.update(target_image_family: "ubuntu-2604")
      postgres_timeline = create_postgres_timeline(location_id:)
      firewall

      st = described_class.assemble(resource_id: postgres_resource.id, timeline_id: postgres_timeline.id, timeline_access: "push", is_representative: true)
      expect(st.subject.image_family).to eq("ubuntu-2604")
      expect(st.subject.vm.boot_image).to eq("postgres-ubuntu-2604")
    end

    it "creates read replica server with catching_up status even when representative" do
      postgres_timeline = create_postgres_timeline(location_id:)
      firewall
      replica_resource = create_postgres_resource(project: user_project, location_id:)
      replica_resource.update(parent_id: postgres_resource.id)
      Firewall.create(name: "#{replica_resource.ubid}-internal-firewall", location_id: Location::HETZNER_FSN1_ID, project_id: Config.postgres_service_project_id)

      st = described_class.assemble(resource_id: replica_resource.id, timeline_id: postgres_timeline.id, timeline_access: "fetch", is_representative: true)
      expect(st.subject.synchronization_status).to eq("catching_up")
    end

    it "attaches internal firewall to underlying VM, if postgres resource has internal firewall" do
      pg = Prog::Postgres::PostgresResourceNexus.assemble(project_id: user_project.id, location_id: Location::HETZNER_FSN1_ID, name: "pg-name-2", target_vm_size: "standard-2", target_storage_size_gib: 128).subject
      pv = pg.servers.first
      expect(pv.vm.vm_firewalls).to eq [pg.internal_firewall]
    end

    it "picks correct base image for AWS-pg16" do
      ami = PgAwsAmi[aws_location_name: "us-west-2", pg_version: "16", arch: "x64", family: "ubuntu-2204"]

      aws_resource = create_postgres_resource(project: user_project, location_id: aws_location.id)
      aws_resource.update(target_version: "16")
      Firewall.create(name: "#{aws_resource.ubid}-internal-firewall", location: aws_location, project: service_project)
      postgres_timeline = create_postgres_timeline(location_id: aws_location.id)

      st = described_class.assemble(resource_id: aws_resource.id, timeline_id: postgres_timeline.id, timeline_access: "push", is_representative: true)
      expect(st.subject.vm.boot_image).to eq(ami.aws_ami_id)
    end

    it "picks correct base image for AWS-pg17" do
      ami = PgAwsAmi[aws_location_name: "us-west-2", pg_version: "17", arch: "x64", family: "ubuntu-2204"]

      aws_resource = create_postgres_resource(project: user_project, location_id: aws_location.id)
      aws_resource.update(target_version: "17")
      Firewall.create(name: "#{aws_resource.ubid}-internal-firewall", location: aws_location, project: service_project)
      postgres_timeline = create_postgres_timeline(location_id: aws_location.id)

      st = described_class.assemble(resource_id: aws_resource.id, timeline_id: postgres_timeline.id, timeline_access: "push", is_representative: true)
      expect(st.subject.vm.boot_image).to eq(ami.aws_ami_id)
    end

    it "requests a separate management nic only for AWS" do
      aws_resource = create_postgres_resource(project: user_project, location_id: aws_location.id)
      Firewall.create(name: "#{aws_resource.ubid}-internal-firewall", location: aws_location, project: service_project)
      st = described_class.assemble(resource_id: aws_resource.id, timeline_id: create_postgres_timeline(location_id: aws_location.id).id, timeline_access: "push", is_representative: true)
      expect(st.subject.vm.management_nic).not_to be_nil
      expect(st.subject.vm.user_nic).not_to be_nil

      hetzner_resource = create_postgres_resource(project: user_project, location_id:)
      Firewall.create(name: "#{hetzner_resource.ubid}-internal-firewall", location_id:, project: service_project)
      st = described_class.assemble(resource_id: hetzner_resource.id, timeline_id: create_postgres_timeline(location_id:).id, timeline_access: "push", is_representative: true)
      expect(st.subject.vm.management_nic).to be_nil
    end

    it "requests a management NIC on GCP under the dual-NIC flag, without an EIP in IPv6 mode" do
      gcp_location = Location[name: "gcp-us-central1"]
      mgmt_subnet = PrivateSubnet.create(name: PrivateSubnet::GCP_MANAGEMENT_SUBNET_NAME, project_id: service_project.id,
        location_id: gcp_location.id, net4: "100.64.0.0/20", net6: "fd1b:9793:dcef:cd0e::/64")
      Strand.create_with_id(mgmt_subnet, prog: "Vnet::Gcp::SubnetNexus", label: "wait")
      user_project.set_ff_postgres_gcp_dual_nic(true)
      assemble = lambda do
        gcp_resource = create_postgres_resource(project: user_project, location_id: gcp_location.id)
        gcp_resource.update(target_vm_size: "c4a-standard-lssd-4")
        Firewall.create(name: "#{gcp_resource.ubid}-internal-firewall", location: gcp_location, project: service_project)
        described_class.assemble(resource_id: gcp_resource.id, timeline_id: create_postgres_timeline(location_id: gcp_location.id).id, timeline_access: "push", is_representative: true).subject.vm
      end

      vm = assemble.call
      expect(vm.management_nic.private_subnet_id).to eq(mgmt_subnet.id)
      expect(vm.management_nic.strand.stack.first["use_eip"]).to be true

      user_project.set_ff_postgres_gcp_ssh_ipv6(true)
      expect(assemble.call.management_nic.strand.stack.first["use_eip"]).to be false

      user_project.set_ff_postgres_gcp_dual_nic(false)
      expect(assemble.call.management_nic).to be_nil
    end

    it "creates the missing GCP management subnet under the dual-NIC flag and gives the server one NIC until it is ready" do
      gcp_location = Location[name: "gcp-us-central1"]
      user_project.set_ff_postgres_gcp_dual_nic(true)
      gcp_resource = create_postgres_resource(project: user_project, location_id: gcp_location.id)
      gcp_resource.update(target_vm_size: "c4a-standard-lssd-4")
      Firewall.create(name: "#{gcp_resource.ubid}-internal-firewall", location: gcp_location, project: service_project)

      st = described_class.assemble(resource_id: gcp_resource.id, timeline_id: create_postgres_timeline(location_id: gcp_location.id).id, timeline_access: "push", is_representative: true)
      expect(st.subject.vm.management_nic).to be_nil
      mgmt_subnet = PrivateSubnet.gcp_management_subnet(gcp_location)
      expect(mgmt_subnet.project_id).to eq(service_project.id)
      expect(mgmt_subnet.strand.label).to eq("start")
    end

    it "sets swap_size_bytes for hobby vm sizes" do
      hobby_resource = create_postgres_resource(project: user_project, location_id:)
      hobby_resource.update(target_vm_size: "hobby-1")
      Firewall.create(name: "#{hobby_resource.ubid}-internal-firewall", location_id:, project: service_project)
      postgres_timeline = create_postgres_timeline(location_id:)

      st = described_class.assemble(resource_id: hobby_resource.id, timeline_id: postgres_timeline.id, timeline_access: "push", is_representative: true)
      expect(st.subject.vm.strand.stack.first["swap_size_bytes"]).to eq(4 * 1024 * 1024 * 1024)
    end

    it "picks correct base image for GCP" do
      gcp_location = Location.create(
        name: "us-central1",
        display_name: "gcp-us-central1",
        ui_name: "gcp-us-central1",
        visible: true,
        provider: "gcp",
        project_id: user_project.id,
      )
      LocationCredentialGcp.create_with_id(gcp_location,
        project_id: "test-gcp-project",
        service_account_email: "test@test-gcp-project.iam.gserviceaccount.com",
        credentials_json: "{}")
      expect(Config).to receive(:postgres_gce_image_gcp_project_id).and_return("image-hosting-project")
      PgGceImage.where(arch: "x64").destroy
      PgGceImage.create(gce_image_name: "postgres-ubuntu-2204-x64-20260218", arch: "x64", pg_versions: ["16", "17", "18"])
      gcp_resource = PostgresResource.create(
        project: user_project,
        location_id: gcp_location.id,
        name: "pg-gcp16",
        target_vm_size: "standard-2",
        target_storage_size_gib: 64,
        superuser_password: "dummy-password",
        target_version: "16",
      )
      Firewall.create(name: "#{gcp_resource.ubid}-internal-firewall", location: gcp_location, project: service_project)
      postgres_timeline = PostgresTimeline.create
      expect(Validation).to receive(:validate_billing_rate)

      st = described_class.assemble(resource_id: gcp_resource.id, timeline_id: postgres_timeline.id, timeline_access: "push", is_representative: true)
      expect(st.subject.vm.boot_image).to eq("projects/image-hosting-project/global/images/postgres-ubuntu-2204-x64-20260218")
    end

    it "raises error if the version is not supported for AWS" do
      # Use an AWS location that doesn't have any AMI records
      new_aws_location = Location.create(
        name: "eu-central-1",
        display_name: "aws-eu-central-1",
        ui_name: "aws-eu-central-1",
        visible: true,
        provider: "aws",
        project_id: user_project.id,
      )
      aws_resource = create_postgres_resource(project: user_project, location_id: new_aws_location.id)
      aws_resource.update(target_version: "16")
      postgres_timeline = create_postgres_timeline(location_id: new_aws_location.id)

      expect {
        described_class.assemble(resource_id: aws_resource.id, timeline_id: postgres_timeline.id, timeline_access: "push", is_representative: true)
      }.to raise_error RuntimeError, "No AMI found for PostgreSQL 16 (x64, ubuntu-2204) in eu-central-1"
    end
  end

  describe "#before_run" do
    it "hops to destroy when resource is gone" do
      nx.incr_destroy
      postgres_server.resource.destroy
      expect { nx.before_run }.to hop("destroy")
    end

    it "hops to destroy when resource is destroying" do
      nx.incr_destroy
      postgres_server.resource.incr_destroying
      expect { nx.before_run }.to hop("destroy")
    end

    it "cancels the destroy if the server is the representative of an alive resource" do
      nx.incr_destroy
      expect { nx.before_run }.not_to hop("destroy")
      expect(Semaphore.where(strand_id: postgres_server.id, name: "destroy").count).to eq(0)
    end

    it "cancels the destroy if the server is picked up for take over" do
      nx.incr_destroy
      postgres_server.update(is_representative: false)
      expect(nx.postgres_server).to receive(:taking_over?).and_return(true)
      expect { nx.before_run }.not_to hop("destroy")
      expect(Semaphore.where(strand_id: postgres_server.id, name: "destroy").count).to eq(0)
    end

    it "does not hop to destroy if already destroying" do
      nx.incr_destroy
      nx.incr_destroying
      postgres_server.update(is_representative: false)
      expect { nx.before_run }.not_to hop("destroy")
    end

    describe "in a label that needs the server to be up" do
      before { st.update(label: "configure") }

      it "does nothing without a request" do
        expect(nx.before_run).to be_nil
      end

      it "leaves for an outage, and repeats the work later" do
        nx.incr_checkup
        expect(sshable).to receive(:_cmd).and_raise(Errno::ECONNREFUSED).at_least(described_class::OUTAGE_SENSITIVE_LABELS.size).times
        described_class::OUTAGE_SENSITIVE_LABELS.each do |label, semaphore|
          st.update(label:)
          expect { nx.before_run }.to hop("unavailable")
          expect(nx.send(:"#{semaphore}_set?")).to be true
          expect(nx.checkup_set?).to be true
        end
      end

      it "pages if the outage interrupts the backfill of the WAL archive" do
        st.update(label: "backfill_wal_archive")
        nx.incr_checkup
        expect(sshable).to receive(:_cmd).and_raise(Errno::ECONNREFUSED).twice
        expect { nx.before_run }.to hop("unavailable")
        expect(Page.from_tag_parts("PGWalArchiveBackfillFailed", server.id).summary).to include("interrupted by an outage")
      end

      it "stays in a take over that still has to switch the timeline" do
        st.update(label: "backfill_wal_archive")
        nx.incr_checkup
        nx.incr_switch_timeline_on_promote
        nx.before_run
        expect(nx.checkup_set?).to be true
      end

      it "stays if the server is up" do
        nx.incr_checkup
        expect(sshable).to receive(:_cmd).and_return("1")
        nx.before_run
        expect(nx.checkup_set?).to be false
      end

      it "stays during a requested restart, and during provisioning" do
        nx.incr_checkup
        nx.incr_restart
        nx.before_run
        expect(nx.checkup_set?).to be false

        nx.incr_checkup
        nx.incr_initial_provisioning
        nx.before_run
        expect(nx.checkup_set?).to be true
      end

      it "leaves requests alone in labels that handle them" do
        st.update(label: "wait")
        nx.incr_checkup
        nx.before_run
        expect(nx.checkup_set?).to be true
      end

      it "leaves for a lockout" do
        nx.incr_lockout
        expect { nx.before_run }.to hop("lockout")
        expect(nx.configure_set?).to be true
      end
    end
  end

  describe "#start" do
    before do
      postgres_server.incr_initial_provisioning
    end

    it "naps if vm not ready" do
      expect { nx.start }.to nap(60)
      expect(Semaphore.where(strand_id: postgres_server.id, name: "initial_provisioning").count).to eq(1)
    end

    it "hops to bootstrap_rhizome when vm is ready" do
      postgres_server.vm.update(provisioned_at: Time.now)
      expect { nx.start }.to hop("bootstrap_rhizome")
      expect(Semaphore.where(strand_id: postgres_server.id, name: "initial_provisioning").count).to eq(1)
    end

    context "when assembled without the provisioning flag" do
      before do
        postgres_server.decr_initial_provisioning
      end

      it "sets the flag while waiting for the vm" do
        expect { nx.start }.to nap(60)
        expect(Semaphore.where(strand_id: postgres_server.id, name: "initial_provisioning").count).to eq(1)
      end

      it "sets the flag before bootstrapping a ready vm" do
        postgres_server.vm.update(provisioned_at: Time.now)
        expect { nx.start }.to hop("bootstrap_rhizome")
        expect(Semaphore.where(strand_id: postgres_server.id, name: "initial_provisioning").count).to eq(1)
      end
    end
  end

  describe "#bootstrap_rhizome" do
    it "buds a bootstrap rhizome process" do
      expect(nx).to receive(:bud).with(Prog::BootstrapRhizome, {"target_folder" => "postgres", "subject_id" => postgres_server.vm.id, "user" => "ubi", "no_bundler_install" => true})
      expect { nx.bootstrap_rhizome }.to hop("wait_bootstrap_rhizome")
    end
  end

  describe "#wait_bootstrap_rhizome" do
    it "turns off MPTCP and hops to mount_data_disk if there are no sub-programs running" do
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/sysctl.d/99-disable-mptcp.conf > /dev/null", stdin: "net.mptcp.enabled=0\n").ordered
      expect(sshable).to receive(:_cmd).with("sudo sysctl --system").ordered
      expect { nx.wait_bootstrap_rhizome }.to hop("mount_data_disk")
    end

    it "naps if there are sub-programs running" do
      Strand.create(parent: st, prog: "BootstrapRhizome", label: "start", stack: [{}], lease: Time.now + 10)
      expect { nx.wait_bootstrap_rhizome }.to nap(5)
    end
  end

  describe "#install_rhizome" do
    it "buds an install rhizome process and waits" do
      expect(nx).to receive(:bud).with(Prog::InstallRhizome, {"target_folder" => "postgres", "subject_id" => postgres_server.vm.id})
      expect { nx.install_rhizome }.to hop("wait_install_rhizome")
    end
  end

  describe "#wait_install_rhizome" do
    it "hops to run_migrations if there are no sub-programs running" do
      expect { nx.wait_install_rhizome }.to hop("run_migrations")
    end

    it "naps if there are sub-programs running" do
      Strand.create(parent: st, prog: "InstallRhizome", label: "start", stack: [{}], lease: Time.now + 10)
      expect { nx.wait_install_rhizome }.to nap(5)
    end
  end

  describe "#run_migrations" do
    it "skips the migrator and returns to wait on a read replica" do
      expect(server).to receive(:read_replica?).and_return(true)
      expect(sshable).not_to receive(:d_check)
      expect { nx.run_migrations }.to hop("wait")
    end

    it "skips the migrator and returns to wait on a standby" do
      expect(server).to receive(:read_replica?).and_return(false)
      expect(server).to receive(:primary?).and_return(false)
      expect(sshable).not_to receive(:d_check)
      expect { nx.run_migrations }.to hop("wait")
    end

    it "launches the migrator on the primary if not started" do
      expect(server).to receive(:read_replica?).and_return(false)
      expect(server).to receive(:primary?).and_return(true)
      expect(sshable).to receive(:d_check).with("migrate").and_return("NotStarted")
      expect(sshable).to receive(:d_run).with("migrate", "sudo", "postgres/bin/migrate")
      expect { nx.run_migrations }.to nap(5)
    end

    it "naps while the migrator is in progress on the primary" do
      expect(server).to receive(:read_replica?).and_return(false)
      expect(server).to receive(:primary?).and_return(true)
      expect(sshable).to receive(:d_check).with("migrate").and_return("InProgress")
      expect { nx.run_migrations }.to nap(5)
    end

    it "cleans the daemon and hops to wait once the migrator succeeds on the primary" do
      expect(server).to receive(:read_replica?).and_return(false)
      expect(server).to receive(:primary?).and_return(true)
      expect(sshable).to receive(:d_check).with("migrate").and_return("Succeeded")
      expect(sshable).to receive(:d_clean).with("migrate")
      expect { nx.run_migrations }.to hop("wait")
    end
  end

  describe "#mount_data_disk" do
    it "formats data disk if format command is not sent yet or failed" do
      expect(server).to receive(:storage_device_paths).and_return(["/dev/vdb"])
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 run format_disk sudo mkfs --type ext4 /dev/vdb", {log: true, stdin: nil})

      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check format_disk").and_return("NotStarted")
      expect { nx.mount_data_disk }.to nap(5)
    end

    it "formats data disk correctly when there are multiple storage volumes" do
      expect(server).to receive(:storage_device_paths).and_return(["/dev/nvme1n1", "/dev/nvme2n1"])
      expect(sshable).to receive(:_cmd).with("sudo mdadm --create --verbose /dev/md0 --level=0 --raid-devices=2 /dev/nvme1n1 /dev/nvme2n1")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 run format_disk sudo mkfs --type ext4 /dev/md0", {log: true, stdin: nil})

      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check format_disk").and_return("NotStarted")
      expect { nx.mount_data_disk }.to nap(5)
    end

    it "mounts data disk if format disk is succeeded and hops to configure_walg_credentials" do
      expect(server).to receive(:storage_device_paths).and_return(["/dev/vdb"])
      expect(sshable).to receive(:_cmd).with("sudo tune2fs /dev/vdb -r 838860").and_return("Succeeded")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check format_disk").and_return("Succeeded")
      expect(sshable).to receive(:_cmd).with("sudo mkdir -p /dat")
      expect(sshable).to receive(:_cmd).with("sudo blkid -s UUID -o value /dev/vdb").and_return("11111111-2222-3333-4444-555555555555\n")
      expect(sshable).to receive(:_cmd).with("sudo common/bin/add_to_fstab UUID=11111111-2222-3333-4444-555555555555 /dat ext4 defaults,noatime 0 0")
      expect(sshable).to receive(:_cmd).with("mountpoint -q /dat || sudo mount /dat")
      expect { nx.mount_data_disk }.to hop("run_init_script")
    end

    it "mounts data disk correctly when there are multiple storage volumes" do
      expect(server).to receive(:storage_size_gib).and_return(128)
      expect(server).to receive(:storage_device_paths).and_return(["/dev/nvme1n1", "/dev/nvme2n1"])
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check format_disk").and_return("Succeeded")
      expect(sshable).to receive(:_cmd).with("sudo mdadm --detail --scan | sudo tee -a /etc/mdadm/mdadm.conf")
      expect(sshable).to receive(:_cmd).with("sudo update-initramfs -u")
      expect(sshable).to receive(:_cmd).with("sudo tune2fs /dev/md0 -r 1677721").and_return("Succeeded")
      expect(sshable).to receive(:_cmd).with("sudo mkdir -p /dat")
      expect(sshable).to receive(:_cmd).with("sudo blkid -s UUID -o value /dev/md0").and_return("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee\n")
      expect(sshable).to receive(:_cmd).with("sudo common/bin/add_to_fstab UUID=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee /dat ext4 defaults,noatime 0 0")
      expect(sshable).to receive(:_cmd).with("mountpoint -q /dat || sudo mount /dat")
      expect { nx.mount_data_disk }.to hop("run_init_script")
    end

    it "naps if script return unknown status" do
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check format_disk").and_return("Unknown")
      expect { nx.mount_data_disk }.to nap(5)
    end
  end

  describe "#run_init_script" do
    it "skips running the init script if not provided" do
      expect(sshable).not_to receive(:_cmd).with("sudo tee /tmp/init_script.sql > /dev/null", anything)
      expect { nx.run_init_script }.to hop("configure_walg_credentials")
    end

    it "runs the init script if provided and is not running already" do
      PostgresInitScript.create_with_id(postgres_resource, init_script: "sudo whoami")
      expect(sshable).to receive(:d_check).with("run_init_script").and_return("NotStarted")
      expect(sshable).to receive(:_cmd).with("sudo tee postgres/bin/init_script.sh > /dev/null", stdin: "sudo whoami")
      expect(sshable).to receive(:_cmd).with("sudo chmod +x postgres/bin/init_script.sh")
      expect(sshable).to receive(:d_run).with("run_init_script", "./postgres/bin/init_script.sh", "primary", stdin: postgres_resource.name)
      expect { nx.run_init_script }.to nap(5)
    end

    it "naps if init script is still running" do
      PostgresInitScript.create_with_id(postgres_resource, init_script: "sudo whoami")
      expect(sshable).to receive(:d_check).with("run_init_script").and_return("InProgress")
      expect { nx.run_init_script }.to nap(5)
    end

    it "hops to configure_walg_credentials if init script is succeeded" do
      PostgresInitScript.create_with_id(postgres_resource, init_script: "sudo whoami")
      expect(sshable).to receive(:d_check).with("run_init_script").and_return("Succeeded")
      expect { nx.run_init_script }.to hop("configure_walg_credentials")
    end

    it "passes standby role for standby servers" do
      standby_nx = create_standby_nexus
      PostgresInitScript.create_with_id(postgres_resource, init_script: "sudo whoami")
      standby_sshable = standby_nx.postgres_server.vm.sshable
      expect(standby_sshable).to receive(:d_check).with("run_init_script").and_return("NotStarted")
      expect(standby_sshable).to receive(:_cmd).with("sudo tee postgres/bin/init_script.sh > /dev/null", stdin: "sudo whoami")
      expect(standby_sshable).to receive(:_cmd).with("sudo chmod +x postgres/bin/init_script.sh")
      expect(standby_sshable).to receive(:d_run).with("run_init_script", "./postgres/bin/init_script.sh", "standby", stdin: postgres_resource.name)
      expect { standby_nx.run_init_script }.to nap(5)
    end

    it "passes read_replica role for read replica servers" do
      replica_resource = create_read_replica_resource(parent: postgres_resource)
      PostgresInitScript.create_with_id(replica_resource, init_script: "sudo whoami")
      replica_server = create_postgres_server(resource: replica_resource, timeline: postgres_timeline, timeline_access: "fetch", is_representative: true)
      replica_nx = described_class.new(replica_server.strand)
      replica_sshable = replica_nx.postgres_server.vm.sshable
      expect(replica_sshable).to receive(:d_check).with("run_init_script").and_return("NotStarted")
      expect(replica_sshable).to receive(:_cmd).with("sudo tee postgres/bin/init_script.sh > /dev/null", stdin: "sudo whoami")
      expect(replica_sshable).to receive(:_cmd).with("sudo chmod +x postgres/bin/init_script.sh")
      expect(replica_sshable).to receive(:d_run).with("run_init_script", "./postgres/bin/init_script.sh", "read_replica", stdin: replica_resource.name)
      expect { replica_nx.run_init_script }.to nap(5)
    end

    it "passes restore role for PITR restore servers" do
      pitr_resource = PostgresResource.create(
        name: "pg-pitr-#{SecureRandom.hex(4)}",
        superuser_password: "dummy-password",
        ha_type: "none",
        target_version: "16",
        location_id:,
        project:,
        target_vm_size: "standard-2",
        target_storage_size_gib: 64,
        restore_target: Time.now,
      )
      PostgresInitScript.create_with_id(pitr_resource, init_script: "sudo whoami")
      pitr_server = create_postgres_server(resource: pitr_resource, timeline: postgres_timeline, timeline_access: "fetch", is_representative: true)
      pitr_nx = described_class.new(pitr_server.strand)
      pitr_sshable = pitr_nx.postgres_server.vm.sshable
      expect(pitr_sshable).to receive(:d_check).with("run_init_script").and_return("NotStarted")
      expect(pitr_sshable).to receive(:_cmd).with("sudo tee postgres/bin/init_script.sh > /dev/null", stdin: "sudo whoami")
      expect(pitr_sshable).to receive(:_cmd).with("sudo chmod +x postgres/bin/init_script.sh")
      expect(pitr_sshable).to receive(:d_run).with("run_init_script", "./postgres/bin/init_script.sh", "restore", stdin: pitr_resource.name)
      expect { pitr_nx.run_init_script }.to nap(5)
    end
  end

  describe "#configure_walg_credentials" do
    it "hops to initialize_empty_database if the server is primary" do
      expect(server).to receive(:refresh_walg_credentials)
      expect(server).to receive(:attach_s3_policy_if_needed)

      expect { nx.configure_walg_credentials }.to hop("initialize_empty_database")
    end

    it "hops to initialize_database_from_backup if the server is not primary" do
      standby = create_postgres_server(resource: postgres_resource, timeline: postgres_timeline, is_representative: false)
      standby_nx = described_class.new(standby.strand)
      expect(standby_nx.postgres_server).to receive(:refresh_walg_credentials)
      expect(standby_nx.postgres_server).to receive(:attach_s3_policy_if_needed)

      expect { standby_nx.configure_walg_credentials }.to hop("initialize_database_from_backup")
    end

    it "runs a wal-g storage check when blob storage exists and hops once it succeeds" do
      expect(server).to receive(:refresh_walg_credentials)
      expect(server).to receive(:attach_s3_policy_if_needed)
      expect(server.timeline).to receive(:blob_storage).and_return(instance_double(MinioCluster))
      expect(sshable).to receive(:_cmd).with("sudo -u postgres /usr/bin/wal-g st check read --config /etc/postgresql/wal-g.env")

      expect { nx.configure_walg_credentials }.to hop("initialize_empty_database")
    end

    it "naps and registers a deadline when wal-g cannot authenticate yet" do
      expect(server).to receive(:refresh_walg_credentials)
      expect(server).to receive(:attach_s3_policy_if_needed)
      expect(server.timeline).to receive(:blob_storage).and_return(instance_double(MinioCluster))
      expect(sshable).to receive(:_cmd).with("sudo -u postgres /usr/bin/wal-g st check read --config /etc/postgresql/wal-g.env")
        .and_raise(Sshable::SshError.new("cmd", "", "NoCredentialProviders", 1, nil))
      expect(nx).to receive(:register_deadline).with("wait", 10 * 60, message: "get WAL-G credentials ready")

      expect { nx.configure_walg_credentials }.to nap(5)
    end
  end

  describe "#initialize_empty_database" do
    it "triggers initialize_empty_database if initialize_empty_database command is not sent yet or failed" do
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 run initialize_empty_database sudo postgres/bin/initialize-empty-database 18 true", {log: true, stdin: nil}).twice

      # NotStarted
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check initialize_empty_database").and_return("NotStarted")
      expect { nx.initialize_empty_database }.to nap(5)

      # Failed
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check initialize_empty_database").and_return("Failed")
      expect { nx.initialize_empty_database }.to nap(5)
    end

    it "hops to refresh_certificates if initialize_empty_database command is succeeded" do
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check initialize_empty_database").and_return("Succeeded")
      expect { nx.initialize_empty_database }.to hop("refresh_certificates")
    end

    it "naps if script return unknown status" do
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check initialize_empty_database").and_return("Unknown")
      expect { nx.initialize_empty_database }.to nap(5)
    end

    it "passes false for strict overcommit when skip_strict_memory_overcommit semaphore is set" do
      postgres_resource.incr_skip_strict_memory_overcommit
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check initialize_empty_database").and_return("NotStarted")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 run initialize_empty_database sudo postgres/bin/initialize-empty-database 18 false", {log: true, stdin: nil})
      expect { nx.initialize_empty_database }.to nap(5)
    end
  end

  describe "#initialize_database_from_backup" do
    it "triggers initialize_database_from_backup if initialize_database_from_backup command is not sent yet or failed" do
      postgres_resource.update(restore_target: Time.now)
      expect(server.timeline).to receive(:latest_backup_label_before_target).and_return("backup-label").twice
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 run initialize_database_from_backup sudo postgres/bin/initialize-database-from-backup 18 backup-label true recovery", {log: true, stdin: nil}).twice

      # NotStarted
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check initialize_database_from_backup").and_return("NotStarted")
      expect { nx.initialize_database_from_backup }.to nap(5)

      # Failed
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check initialize_database_from_backup").and_return("Failed")
      expect { nx.initialize_database_from_backup }.to nap(5)
    end

    it "resolves page, cleans up the stack and hops if initialize_database_from_backup command is succeeded" do
      page = Prog::PageNexus.assemble("#{server.ubid} initialize database from backup failed after 3 attempts",
        ["PGInitializeDatabaseFromBackupFailed", server.id], server.ubid, resource_id: server.id).subject
      refresh_frame(nx, new_values: {"disk_usage" => 1024, "initialize_database_from_backup_try_count" => 3})

      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check initialize_database_from_backup").and_return("Succeeded")
      expect { nx.initialize_database_from_backup }.to hop("refresh_certificates")
      expect(Semaphore.where(strand_id: page.id, name: "resolve").count).to eq(1)

      expect(nx.strand.stack[0]["disk_usage"]).to be_nil
      expect(nx.strand.stack[0]["initialize_database_from_backup_try_count"]).to be_nil
    end

    it "cleans up the stack and hops when succeeded without an existing page" do
      refresh_frame(nx, new_values: {"disk_usage" => 1024, "initialize_database_from_backup_try_count" => 3})

      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check initialize_database_from_backup").and_return("Succeeded")
      expect { nx.initialize_database_from_backup }.to hop("refresh_certificates")

      expect(nx.strand.stack[0]["disk_usage"]).to be_nil
      expect(nx.strand.stack[0]["initialize_database_from_backup_try_count"]).to be_nil
    end

    it "naps if script return unknown status" do
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check initialize_database_from_backup").and_return("Unknown")
      expect { nx.initialize_database_from_backup }.to nap(5)
    end

    it "passes false for strict overcommit when skip_strict_memory_overcommit semaphore is set" do
      postgres_resource.update(restore_target: Time.now)
      postgres_resource.incr_skip_strict_memory_overcommit
      expect(server.timeline).to receive(:latest_backup_label_before_target).and_return("backup-label")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check initialize_database_from_backup").and_return("NotStarted")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 run initialize_database_from_backup sudo postgres/bin/initialize-database-from-backup 18 backup-label false recovery", {log: true, stdin: nil})
      expect { nx.initialize_database_from_backup }.to nap(5)
    end

    it "triggers initialize_database_from_backup with LATEST as backup_label for standbys" do
      server
      standby = create_postgres_server(resource: postgres_resource, timeline: postgres_timeline, is_representative: false)
      standby_nx = described_class.new(standby.strand)
      standby_sshable = standby_nx.postgres_server.vm.sshable
      expect(standby_nx.postgres_server.timeline).to receive(:any_backup?).and_return(true)
      expect(standby_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check initialize_database_from_backup").and_return("NotStarted")
      expect(standby_sshable).to receive(:_cmd).with("common/bin/daemonizer2 run initialize_database_from_backup sudo postgres/bin/initialize-database-from-backup 18 LATEST true standby", {log: true, stdin: nil})
      expect { standby_nx.initialize_database_from_backup }.to nap(5)
    end

    it "skips listing backups for standbys when timeline records a completed backup" do
      standby_nx = create_standby_nexus
      standby = standby_nx.postgres_server
      standby.timeline.update(latest_backup_lsn: "0/16B3748")
      expect(standby.timeline).not_to receive(:any_backup?)
      expect(standby.vm.sshable).to receive(:_cmd).with("common/bin/daemonizer2 check initialize_database_from_backup").and_return("NotStarted")
      expect(standby.vm.sshable).to receive(:_cmd).with("common/bin/daemonizer2 run initialize_database_from_backup sudo postgres/bin/initialize-database-from-backup 18 LATEST true standby", {log: true, stdin: nil})
      expect { standby_nx.initialize_database_from_backup }.to nap(5)
    end

    it "waits without listing backups while first backup of timeline is in progress" do
      standby_nx = create_standby_nexus
      standby = standby_nx.postgres_server
      standby.timeline.update(backup_inprogress_server_id: standby.id)
      expect(standby.timeline).not_to receive(:any_backup?)
      expect(standby.vm.sshable).to receive(:_cmd).with("common/bin/daemonizer2 check initialize_database_from_backup").and_return("NotStarted")
      expect { standby_nx.initialize_database_from_backup }.to nap(60)
      expect(frame_value(standby_nx, "initialize_database_from_backup_try_count")).to be_nil
    end

    it "extends the setup deadline without retrying when no backup is available" do
      standby_nx = create_standby_nexus
      standby = standby_nx.postgres_server
      refresh_frame(standby_nx, new_values: {"deadline_target" => "wait", "deadline_at" => (Time.now + 60).to_s, "initialize_database_from_backup_try_count" => 3})
      expect(standby.timeline).to receive(:any_backup?).and_return(false)
      expect(standby.vm.sshable).to receive(:_cmd).with("common/bin/daemonizer2 check initialize_database_from_backup").and_return("Failed")
      expect { standby_nx.initialize_database_from_backup }.to nap(60)
      expect(Time.new(frame_value(standby_nx, "deadline_at"))).to be > Time.now + 9 * 60
      expect(frame_value(standby_nx, "initialize_database_from_backup_try_count")).to eq(3)
      expect(Page.from_tag_parts("PGInitializeDatabaseFromBackupFailed", standby.id)).to be_nil
    end

    it "extends deadline when disk usage increases during InProgress" do
      standby_nx = create_standby_nexus
      standby_sshable = standby_nx.postgres_server.vm.sshable
      expect(standby_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check initialize_database_from_backup").and_return("InProgress")
      expect(standby_nx.postgres_server).to receive(:data_disk_usage).and_return(1024000)
      expect(standby_nx).to receive(:register_deadline).with("wait", 10 * 60, allow_extension: 24 * 60 * 60, message: "finish initializing database from backup")
      expect { standby_nx.initialize_database_from_backup }.to nap(5)
      expect(standby_nx.strand.stack[0]["disk_usage"]).to eq(1024000)
    end

    it "does not extend deadline when disk usage has not increased during InProgress" do
      standby_nx = create_standby_nexus
      standby_sshable = standby_nx.postgres_server.vm.sshable
      refresh_frame(standby_nx, new_values: {"disk_usage" => 2048000})
      expect(standby_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check initialize_database_from_backup").and_return("InProgress")
      expect(standby_nx.postgres_server).to receive(:data_disk_usage).and_return(2048000)
      expect(standby_nx).not_to receive(:register_deadline)
      expect { standby_nx.initialize_database_from_backup }.to nap(5)
      expect(frame_value(standby_nx, "disk_usage")).to eq(2048000)
    end

    it "increments try count on Failed" do
      postgres_resource.update(restore_target: Time.now)
      expect(server.timeline).to receive(:latest_backup_label_before_target).and_return("backup-label")
      expect(sshable).to receive(:_cmd).with(/daemonizer2 run/, anything)
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check initialize_database_from_backup").and_return("Failed")
      expect { nx.initialize_database_from_backup }.to nap(5)
      expect(nx.strand.stack[0]["initialize_database_from_backup_try_count"]).to eq(1)
    end

    it "creates a page when try count reaches 3" do
      refresh_frame(nx, new_values: {"initialize_database_from_backup_try_count" => 3})
      postgres_resource.update(restore_target: Time.now)
      expect(server.timeline).to receive(:latest_backup_label_before_target).and_return("backup-label")
      expect(sshable).to receive(:_cmd).with(/daemonizer2 run/, anything)
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check initialize_database_from_backup").and_return("Failed")

      expect { nx.initialize_database_from_backup }.to nap(5)
      expect(Page.from_tag_parts("PGInitializeDatabaseFromBackupFailed", server.id).resource_id).to eq(server.id)
    end
  end

  describe "#refresh_certificates" do
    it "waits for certificate creation by the parent resource" do
      server.resource.update(server_cert: nil)
      expect { nx.refresh_certificates }.to nap(5)

      server.resource.update(server_cert: "1", client_root_cert_1: nil)
      expect { nx.refresh_certificates }.to nap(5)
    end

    it "pushes certificates to vm and hops to configure_prometheus during initial provisioning" do
      nx.incr_initial_provisioning
      nx.postgres_server.resource.update(trusted_ca_certs: nil)
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/ssl/certs/ca.crt > /dev/null", stdin: "client_root_cert_1\nclient_root_cert_2")
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/ssl/certs/server-ca.crt > /dev/null", stdin: "root_cert_1\nroot_cert_2")
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/ssl/certs/server.crt > /dev/null", stdin: "server_cert")
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/ssl/certs/server.key > /dev/null", stdin: "server_cert_key")
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/ssl/certs/client.crt > /dev/null", stdin: "client_cert")
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/ssl/certs/client.key > /dev/null", stdin: "client_cert_key")
      expect(sshable).to receive(:_cmd).with("sudo chgrp cert_readers /etc/ssl/certs/ca.crt && sudo chmod 640 /etc/ssl/certs/ca.crt")
      expect(sshable).to receive(:_cmd).with("sudo chgrp cert_readers /etc/ssl/certs/server-ca.crt && sudo chmod 640 /etc/ssl/certs/server-ca.crt")
      expect(sshable).to receive(:_cmd).with("sudo chgrp cert_readers /etc/ssl/certs/server.crt && sudo chmod 640 /etc/ssl/certs/server.crt")
      expect(sshable).to receive(:_cmd).with("sudo chgrp cert_readers /etc/ssl/certs/server.key && sudo chmod 640 /etc/ssl/certs/server.key")
      expect(sshable).to receive(:_cmd).with("sudo chgrp cert_readers /etc/ssl/certs/client.crt && sudo chmod 640 /etc/ssl/certs/client.crt")
      expect(sshable).to receive(:_cmd).with("sudo chgrp cert_readers /etc/ssl/certs/client.key && sudo chmod 640 /etc/ssl/certs/client.key")

      expect(nx.postgres_server).to receive(:refresh_walg_credentials)

      expect { nx.refresh_certificates }.to hop("configure_metrics")
    end

    it "skips server-ca.crt if there are no root certificates" do
      nx.incr_initial_provisioning
      nx.postgres_server.resource.update(trusted_ca_certs: nil, root_cert_1: nil, root_cert_2: nil)
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/ssl/certs/ca.crt > /dev/null", stdin: "client_root_cert_1\nclient_root_cert_2")
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/ssl/certs/server.crt > /dev/null", stdin: "server_cert")
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/ssl/certs/server.key > /dev/null", stdin: "server_cert_key")
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/ssl/certs/client.crt > /dev/null", stdin: "client_cert")
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/ssl/certs/client.key > /dev/null", stdin: "client_cert_key")
      expect(sshable).to receive(:_cmd).with("sudo chgrp cert_readers /etc/ssl/certs/ca.crt && sudo chmod 640 /etc/ssl/certs/ca.crt")
      expect(sshable).to receive(:_cmd).with("sudo chgrp cert_readers /etc/ssl/certs/server.crt && sudo chmod 640 /etc/ssl/certs/server.crt")
      expect(sshable).to receive(:_cmd).with("sudo chgrp cert_readers /etc/ssl/certs/server.key && sudo chmod 640 /etc/ssl/certs/server.key")
      expect(sshable).to receive(:_cmd).with("sudo chgrp cert_readers /etc/ssl/certs/client.crt && sudo chmod 640 /etc/ssl/certs/client.crt")
      expect(sshable).to receive(:_cmd).with("sudo chgrp cert_readers /etc/ssl/certs/client.key && sudo chmod 640 /etc/ssl/certs/client.key")

      expect(nx.postgres_server).to receive(:refresh_walg_credentials)

      expect { nx.refresh_certificates }.to hop("configure_metrics")
    end

    it "hops to wait at times other than the initial provisioning" do
      server.resource.update(trusted_ca_certs: nil)
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/ssl/certs/ca.crt > /dev/null", stdin: "client_root_cert_1\nclient_root_cert_2")
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/ssl/certs/server-ca.crt > /dev/null", stdin: "root_cert_1\nroot_cert_2")
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/ssl/certs/server.crt > /dev/null", stdin: "server_cert")
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/ssl/certs/server.key > /dev/null", stdin: "server_cert_key")
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/ssl/certs/client.crt > /dev/null", stdin: "client_cert")
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/ssl/certs/client.key > /dev/null", stdin: "client_cert_key")
      expect(sshable).to receive(:_cmd).with("sudo chgrp cert_readers /etc/ssl/certs/ca.crt && sudo chmod 640 /etc/ssl/certs/ca.crt")
      expect(sshable).to receive(:_cmd).with("sudo chgrp cert_readers /etc/ssl/certs/server-ca.crt && sudo chmod 640 /etc/ssl/certs/server-ca.crt")
      expect(sshable).to receive(:_cmd).with("sudo chgrp cert_readers /etc/ssl/certs/server.crt && sudo chmod 640 /etc/ssl/certs/server.crt")
      expect(sshable).to receive(:_cmd).with("sudo chgrp cert_readers /etc/ssl/certs/server.key && sudo chmod 640 /etc/ssl/certs/server.key")
      expect(sshable).to receive(:_cmd).with("sudo chgrp cert_readers /etc/ssl/certs/client.crt && sudo chmod 640 /etc/ssl/certs/client.crt")
      expect(sshable).to receive(:_cmd).with("sudo chgrp cert_readers /etc/ssl/certs/client.key && sudo chmod 640 /etc/ssl/certs/client.key")
      expect(sshable).to receive(:_cmd).with("sudo -u postgres pg_ctlcluster 18 main reload")
      expect(sshable).to receive(:_cmd).with("sudo systemctl reload pgbouncer@*.service")
      expect(server).to receive(:refresh_walg_credentials)
      expect { nx.refresh_certificates }.to hop("wait")
    end
  end

  describe "#postgres_exporter_queries_yaml" do
    it "returns YAML containing all keys from config/postgres_exporter_queries.yml" do
      expect(YAML.safe_load(nx.send(:postgres_exporter_queries_yaml)))
        .to include(YAML.safe_load_file("config/postgres_exporter_queries.yml"))
    end
  end

  describe "#configure_metrics" do
    let(:metrics_config) { {interval: "30s", endpoints: ["https://localhost:9100/metrics"], metrics_dir: "/home/ubi/postgres/metrics"} }

    it "configures prometheus and metrics during initial provisioning" do
      nx.incr_initial_provisioning
      expect(sshable).to receive(:_cmd).with("sudo mkdir -p /usr/local/share/postgresql")
      expect(sshable).to receive(:_cmd).with("sudo tee /usr/local/share/postgresql/postgres_exporter_queries.yaml > /dev/null", stdin: anything)
      expect(sshable).to receive(:_cmd).with("sudo -u prometheus tee /home/prometheus/web-config.yml > /dev/null", stdin: anything)
      expect(sshable).to receive(:_cmd).with("sudo -u prometheus tee /home/prometheus/prometheus.yml > /dev/null", stdin: anything)
      expect(sshable).to receive(:_cmd).with("sudo systemctl enable --now postgres_exporter")
      expect(sshable).to receive(:_cmd).with("sudo systemctl enable --now node_exporter")
      expect(sshable).to receive(:_cmd).with("sudo systemctl enable --now prometheus")

      # Configure metrics expectations
      expect(nx.postgres_server).to receive(:metrics_config).and_return(metrics_config)
      expect(sshable).to receive(:_cmd).with("mkdir -p /home/ubi/postgres/metrics")
      expect(sshable).to receive(:_cmd).with("tee /home/ubi/postgres/metrics/config.json > /dev/null", stdin: metrics_config.to_json)
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/systemd/system/postgres-metrics.service > /dev/null", stdin: anything)
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/systemd/system/postgres-metrics.timer > /dev/null", stdin: anything)
      expect(sshable).to receive(:_cmd).with("sudo mkdir -p /var/lib/node_exporter")
      expect(sshable).to receive(:_cmd).with("sudo chown ubi_monitoring:ubi_monitoring /var/lib/node_exporter")
      expect(sshable).to receive(:_cmd).with(
        "sudo tee /etc/systemd/system/pg-collect-metrics.service > /dev/null",
        stdin: %r{User=ubi_monitoring.*AmbientCapabilities=CAP_DAC_READ_SEARCH.*ExecStart=/usr/bin/env ruby}m,
      )
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/systemd/system/pg-collect-metrics.timer > /dev/null", stdin: anything)
      expect(sshable).to receive(:_cmd).with("sudo systemctl daemon-reload")
      expect(sshable).to receive(:_cmd).with("sudo rm -f /tmp/#{OpenSSL::Digest::SHA256.hexdigest("/var/lib/node_exporter/pg_metrics.prom.tmp")}.lock /var/lib/node_exporter/pg_metrics.prom.tmp.lock /var/lib/node_exporter/pg_metrics.prom.tmp")
      expect(sshable).to receive(:_cmd).with("sudo systemctl enable --now postgres-metrics.timer")
      expect(sshable).to receive(:_cmd).with("sudo systemctl enable --now pg-collect-metrics.timer")

      expect { nx.configure_metrics }.to hop("configure_logs")
    end

    it "configures prometheus and metrics during initial provisioning and hops to configure_logs on AWS" do
      aws_location = Location.create(
        name: "us-west-2",
        display_name: "aws-us-west-2",
        ui_name: "aws-us-west-2",
        visible: true,
        provider: "aws",
      )
      aws_timeline = create_postgres_timeline(location_id: aws_location.id)
      server.update(timeline: aws_timeline)

      nx.incr_initial_provisioning
      expect(sshable).to receive(:_cmd).with("sudo mkdir -p /usr/local/share/postgresql")
      expect(sshable).to receive(:_cmd).with("sudo tee /usr/local/share/postgresql/postgres_exporter_queries.yaml > /dev/null", stdin: anything)
      expect(sshable).to receive(:_cmd).with("sudo -u prometheus tee /home/prometheus/web-config.yml > /dev/null", stdin: anything)
      expect(sshable).to receive(:_cmd).with("sudo -u prometheus tee /home/prometheus/prometheus.yml > /dev/null", stdin: anything)
      expect(sshable).to receive(:_cmd).with("sudo systemctl enable --now postgres_exporter")
      expect(sshable).to receive(:_cmd).with("sudo systemctl enable --now node_exporter")
      expect(sshable).to receive(:_cmd).with("sudo systemctl enable --now prometheus")
      expect(sshable).to receive(:_cmd).with("sudo systemctl enable --now wal-g")

      # Configure metrics expectations
      expect(nx.postgres_server).to receive(:metrics_config).and_return(metrics_config)
      expect(sshable).to receive(:_cmd).with("mkdir -p /home/ubi/postgres/metrics")
      expect(sshable).to receive(:_cmd).with("tee /home/ubi/postgres/metrics/config.json > /dev/null", stdin: metrics_config.to_json)
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/systemd/system/postgres-metrics.service > /dev/null", stdin: anything)
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/systemd/system/postgres-metrics.timer > /dev/null", stdin: anything)
      expect(sshable).to receive(:_cmd).with("sudo mkdir -p /var/lib/node_exporter")
      expect(sshable).to receive(:_cmd).with("sudo chown ubi_monitoring:ubi_monitoring /var/lib/node_exporter")
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/systemd/system/pg-collect-metrics.service > /dev/null", stdin: anything)
      expect(sshable).to receive(:_cmd).with("sudo tee /etc/systemd/system/pg-collect-metrics.timer > /dev/null", stdin: anything)
      expect(sshable).to receive(:_cmd).with("sudo systemctl daemon-reload")
      expect(sshable).to receive(:_cmd).with("sudo rm -f /tmp/#{OpenSSL::Digest::SHA256.hexdigest("/var/lib/node_exporter/pg_metrics.prom.tmp")}.lock /var/lib/node_exporter/pg_metrics.prom.tmp.lock /var/lib/node_exporter/pg_metrics.prom.tmp")
      expect(sshable).to receive(:_cmd).with("sudo systemctl enable --now postgres-metrics.timer")
      expect(sshable).to receive(:_cmd).with("sudo systemctl enable --now pg-collect-metrics.timer")

      nx.postgres_server.resource.project.set_ff_aws_cloudwatch_logs(true)
      expect { nx.configure_metrics }.to hop("configure_logs")
    end

    it "configures prometheus and metrics and hops to wait at times other than initial provisioning" do
      server
      standby = create_postgres_server(resource: postgres_resource, timeline: postgres_timeline, is_representative: false)
      standby_nx = described_class.new(standby.strand)
      standby_server = standby_nx.postgres_server
      standby_sshable = standby_server.vm.sshable

      # Prometheus expectations
      expect(standby_sshable).to receive(:_cmd).with("sudo mkdir -p /usr/local/share/postgresql")
      expect(standby_sshable).to receive(:_cmd).with("sudo tee /usr/local/share/postgresql/postgres_exporter_queries.yaml > /dev/null", stdin: anything)
      expect(standby_sshable).to receive(:_cmd).with("sudo -u prometheus tee /home/prometheus/web-config.yml > /dev/null", stdin: anything)
      expect(standby_sshable).to receive(:_cmd).with("sudo -u prometheus tee /home/prometheus/prometheus.yml > /dev/null", stdin: /ubicloud_resource_role: standby/)
      expect(standby_sshable).to receive(:_cmd).with("sudo systemctl reload postgres_exporter || sudo systemctl restart postgres_exporter")
      expect(standby_sshable).to receive(:_cmd).with("sudo systemctl reload node_exporter || sudo systemctl restart node_exporter")
      expect(standby_sshable).to receive(:_cmd).with("sudo systemctl reload prometheus || sudo systemctl restart prometheus")

      # Configure metrics expectations
      expect(standby_server).to receive(:metrics_config).and_return(metrics_config)
      expect(standby_sshable).to receive(:_cmd).with("mkdir -p /home/ubi/postgres/metrics")
      expect(standby_sshable).to receive(:_cmd).with("tee /home/ubi/postgres/metrics/config.json > /dev/null", stdin: metrics_config.to_json)
      expect(standby_sshable).to receive(:_cmd).with("sudo tee /etc/systemd/system/postgres-metrics.service > /dev/null", stdin: anything)
      expect(standby_sshable).to receive(:_cmd).with("sudo tee /etc/systemd/system/postgres-metrics.timer > /dev/null", stdin: anything)
      expect(standby_sshable).to receive(:_cmd).with("sudo mkdir -p /var/lib/node_exporter")
      expect(standby_sshable).to receive(:_cmd).with("sudo chown ubi_monitoring:ubi_monitoring /var/lib/node_exporter")
      expect(standby_sshable).to receive(:_cmd).with("sudo tee /etc/systemd/system/pg-collect-metrics.service > /dev/null", stdin: anything)
      expect(standby_sshable).to receive(:_cmd).with("sudo tee /etc/systemd/system/pg-collect-metrics.timer > /dev/null", stdin: anything)
      expect(standby_sshable).to receive(:_cmd).with("sudo systemctl daemon-reload")
      expect(standby_sshable).to receive(:_cmd).with("sudo rm -f /tmp/#{OpenSSL::Digest::SHA256.hexdigest("/var/lib/node_exporter/pg_metrics.prom.tmp")}.lock /var/lib/node_exporter/pg_metrics.prom.tmp.lock /var/lib/node_exporter/pg_metrics.prom.tmp")

      expect { standby_nx.configure_metrics }.to hop("wait")
    end

    it "uses default interval if not specified in config" do
      server
      config_without_interval = {endpoints: ["https://localhost:9100/metrics"], metrics_dir: "/home/ubi/postgres/metrics"}

      standby = create_postgres_server(resource: postgres_resource, timeline: postgres_timeline, is_representative: false)
      standby_nx = described_class.new(standby.strand)
      standby_server = standby_nx.postgres_server
      standby_sshable = standby_server.vm.sshable

      # Prometheus expectations
      expect(standby_sshable).to receive(:_cmd).with("sudo mkdir -p /usr/local/share/postgresql")
      expect(standby_sshable).to receive(:_cmd).with("sudo tee /usr/local/share/postgresql/postgres_exporter_queries.yaml > /dev/null", stdin: anything)
      expect(standby_sshable).to receive(:_cmd).with("sudo -u prometheus tee /home/prometheus/web-config.yml > /dev/null", stdin: anything)
      expect(standby_sshable).to receive(:_cmd).with("sudo -u prometheus tee /home/prometheus/prometheus.yml > /dev/null", stdin: /ubicloud_resource_role: standby/)
      expect(standby_sshable).to receive(:_cmd).with("sudo systemctl reload postgres_exporter || sudo systemctl restart postgres_exporter")
      expect(standby_sshable).to receive(:_cmd).with("sudo systemctl reload node_exporter || sudo systemctl restart node_exporter")
      expect(standby_sshable).to receive(:_cmd).with("sudo systemctl reload prometheus || sudo systemctl restart prometheus")

      # Configure metrics expectations with default interval
      expect(standby_server).to receive(:metrics_config).and_return(config_without_interval)
      expect(standby_sshable).to receive(:_cmd).with("mkdir -p /home/ubi/postgres/metrics")
      expect(standby_sshable).to receive(:_cmd).with("tee /home/ubi/postgres/metrics/config.json > /dev/null", stdin: config_without_interval.to_json)
      expect(standby_sshable).to receive(:_cmd).with("sudo tee /etc/systemd/system/postgres-metrics.service > /dev/null", stdin: anything)
      expect(standby_sshable).to receive(:_cmd).with("sudo tee /etc/systemd/system/postgres-metrics.timer > /dev/null", stdin: /OnUnitActiveSec=15s/)
      expect(standby_sshable).to receive(:_cmd).with("sudo mkdir -p /var/lib/node_exporter")
      expect(standby_sshable).to receive(:_cmd).with("sudo chown ubi_monitoring:ubi_monitoring /var/lib/node_exporter")
      expect(standby_sshable).to receive(:_cmd).with("sudo tee /etc/systemd/system/pg-collect-metrics.service > /dev/null", stdin: anything)
      expect(standby_sshable).to receive(:_cmd).with("sudo tee /etc/systemd/system/pg-collect-metrics.timer > /dev/null", stdin: anything)
      expect(standby_sshable).to receive(:_cmd).with("sudo systemctl daemon-reload")
      expect(standby_sshable).to receive(:_cmd).with("sudo rm -f /tmp/#{OpenSSL::Digest::SHA256.hexdigest("/var/lib/node_exporter/pg_metrics.prom.tmp")}.lock /var/lib/node_exporter/pg_metrics.prom.tmp.lock /var/lib/node_exporter/pg_metrics.prom.tmp")

      expect { standby_nx.configure_metrics }.to hop("wait")
    end

    it "labels the metrics with the resource and includes remote_write config when metric_destinations exist" do
      server
      PostgresMetricDestination.create(
        postgres_resource:,
        url: "https://basic.example.com/write",
        username: "metrics_user",
        password: "metrics_pass",
      )
      PostgresMetricDestination.create(
        postgres_resource:,
        url: "https://bearer.example.com/write",
        options: {"authorization" => {"type" => "Bearer", "credentials" => "my_token"}},
      )
      PostgresMetricDestination.create(
        postgres_resource:,
        url: "https://headers.example.com/write",
        options: {"headers" => {"X-Scope-OrgID" => "tenant1"}},
      )

      standby = create_postgres_server(resource: postgres_resource, timeline: postgres_timeline, is_representative: false)
      standby_nx = described_class.new(standby.strand)
      standby_server = standby_nx.postgres_server
      standby_sshable = standby_server.vm.sshable
      prometheus_config = nil

      # Prometheus expectations
      expect(standby_sshable).to receive(:_cmd).with("sudo mkdir -p /usr/local/share/postgresql")
      expect(standby_sshable).to receive(:_cmd).with("sudo tee /usr/local/share/postgresql/postgres_exporter_queries.yaml > /dev/null", stdin: anything)
      expect(standby_sshable).to receive(:_cmd).with("sudo -u prometheus tee /home/prometheus/web-config.yml > /dev/null", stdin: anything)
      expect(standby_sshable).to receive(:_cmd).with("sudo -u prometheus tee /home/prometheus/prometheus.yml > /dev/null", stdin: anything) { |_, stdin:| prometheus_config = stdin }
      expect(standby_sshable).to receive(:_cmd).with("sudo systemctl reload postgres_exporter || sudo systemctl restart postgres_exporter")
      expect(standby_sshable).to receive(:_cmd).with("sudo systemctl reload node_exporter || sudo systemctl restart node_exporter")
      expect(standby_sshable).to receive(:_cmd).with("sudo systemctl reload prometheus || sudo systemctl restart prometheus")

      # Configure metrics expectations
      expect(standby_server).to receive(:metrics_config).and_return(metrics_config)
      expect(standby_sshable).to receive(:_cmd).with("mkdir -p /home/ubi/postgres/metrics")
      expect(standby_sshable).to receive(:_cmd).with("tee /home/ubi/postgres/metrics/config.json > /dev/null", stdin: metrics_config.to_json)
      expect(standby_sshable).to receive(:_cmd).with("sudo tee /etc/systemd/system/postgres-metrics.service > /dev/null", stdin: anything)
      expect(standby_sshable).to receive(:_cmd).with("sudo tee /etc/systemd/system/postgres-metrics.timer > /dev/null", stdin: anything)
      expect(standby_sshable).to receive(:_cmd).with("sudo mkdir -p /var/lib/node_exporter")
      expect(standby_sshable).to receive(:_cmd).with("sudo chown ubi_monitoring:ubi_monitoring /var/lib/node_exporter")
      expect(standby_sshable).to receive(:_cmd).with("sudo tee /etc/systemd/system/pg-collect-metrics.service > /dev/null", stdin: anything)
      expect(standby_sshable).to receive(:_cmd).with("sudo tee /etc/systemd/system/pg-collect-metrics.timer > /dev/null", stdin: anything)
      expect(standby_sshable).to receive(:_cmd).with("sudo systemctl daemon-reload")
      expect(standby_sshable).to receive(:_cmd).with("sudo rm -f /tmp/#{OpenSSL::Digest::SHA256.hexdigest("/var/lib/node_exporter/pg_metrics.prom.tmp")}.lock /var/lib/node_exporter/pg_metrics.prom.tmp.lock /var/lib/node_exporter/pg_metrics.prom.tmp")

      expect { standby_nx.configure_metrics }.to hop("wait")

      config = YAML.safe_load(prometheus_config)
      expect(config["global"]["external_labels"]).to eq(
        "ubicloud_resource_id" => postgres_resource.ubid,
        "ubicloud_resource_name" => postgres_resource.name,
        "ubicloud_resource_role" => "standby",
      )
      expect(config["remote_write"].sort_by { it["url"] }).to eq([
        {"url" => "https://basic.example.com/write", "basic_auth" => {"username" => "metrics_user", "password" => "metrics_pass"}},
        {"url" => "https://bearer.example.com/write", "authorization" => {"type" => "Bearer", "credentials" => "my_token"}},
        {"url" => "https://headers.example.com/write", "headers" => {"X-Scope-OrgID" => "tenant1"}},
      ])
    end
  end

  describe "#configure_logs" do
    let(:logs_config) { {instance: "pg123", server_role: "primary", version: "17", log_destinations: []} }

    before do
      allow(nx.postgres_server).to receive(:logs_config).and_return(logs_config)
    end

    it "runs configure-logs even if a parseable resource is available but log aggregation is not setup yet" do
      ParseableResource.create(
        project_id: Config.postgres_service_project_id,
        location_id: Location::HETZNER_FSN1_ID,
        private_subnet_id: private_subnet.id,
        name: "test-parseable",
        admin_user: "admin",
        admin_password: "test-password",
        blob_storage_access_key: "access-key-1234",
        blob_storage_secret_key: "secret-key-5678",
        target_vm_size: "standard-2",
        target_storage_size_gib: 100,
      )
      expect(sshable).to receive(:d_check).with("configure_logs").and_return("NotStarted")
      expect(sshable).to receive(:d_run).with("configure_logs", "/home/ubi/postgres/bin/configure-logs", stdin: logs_config.to_json)
      expect { nx.configure_logs }.to nap(5)
    end

    it "runs configure-logs when NotStarted and log aggregation is setup" do
      ParseableResource.create(
        project_id: Config.postgres_service_project_id,
        location_id: Location::HETZNER_FSN1_ID,
        private_subnet_id: private_subnet.id,
        name: "test-parseable",
        admin_user: "admin",
        admin_password: "test-password",
        blob_storage_access_key: "access-key-1234",
        blob_storage_secret_key: "secret-key-5678",
        target_vm_size: "standard-2",
        target_storage_size_gib: 100,
      )
      postgres_resource.update(parseable_password: "dummy")
      expect(sshable).to receive(:d_check).with("configure_logs").and_return("NotStarted")
      expect(sshable).to receive(:d_run).with("configure_logs", "/home/ubi/postgres/bin/configure-logs", stdin: logs_config.to_json)
      expect { nx.configure_logs }.to nap(5)
    end

    it "runs configure-logs when NotStarted" do
      expect(sshable).to receive(:d_check).with("configure_logs").and_return("NotStarted")
      expect(sshable).to receive(:d_run).with("configure_logs", "/home/ubi/postgres/bin/configure-logs", stdin: logs_config.to_json)
      expect { nx.configure_logs }.to nap(5)
    end

    it "naps while InProgress" do
      expect(sshable).to receive(:d_check).with("configure_logs").and_return("InProgress")
      expect { nx.configure_logs }.to nap(5)
    end

    it "hops to configure after success during initial provisioning" do
      nx.incr_initial_provisioning
      expect(sshable).to receive(:d_check).with("configure_logs").and_return("Succeeded")
      expect(sshable).to receive(:d_clean).with("configure_logs")
      expect { nx.configure_logs }.to hop("configure")
    end

    it "hops to configure during initial provisioning regardless of the feature flag" do
      nx.incr_initial_provisioning
      nx.postgres_server.resource.project.set_ff_aws_cloudwatch_logs(true)
      aws_location = Location.create(name: "us-west-2", display_name: "aws-us-west-2", ui_name: "aws-us-west-2", visible: true, provider: "aws")
      aws_timeline = create_postgres_timeline(location_id: aws_location.id)
      server.update(timeline: aws_timeline)
      expect(sshable).to receive(:d_check).with("configure_logs").and_return("Succeeded")
      expect(sshable).to receive(:d_clean).with("configure_logs")
      expect { nx.configure_logs }.to hop("configure")
    end

    it "hops to wait after success outside of initial provisioning" do
      expect(sshable).to receive(:d_check).with("configure_logs").and_return("Succeeded")
      expect(sshable).to receive(:d_clean).with("configure_logs")
      expect { nx.configure_logs }.to hop("wait")
    end
  end

  describe "#configure" do
    it "triggers configure if configure command is not sent yet or failed" do
      expect(server).to receive(:configure_hash).and_return("dummy-configure-hash").twice
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 run configure_postgres sudo postgres/bin/configure 18", {log: true, stdin: JSON.generate("dummy-configure-hash")}).twice

      # NotStarted
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check configure_postgres").and_return("NotStarted")
      expect { nx.configure }.to nap(5)

      # Failed
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check configure_postgres").and_return("Failed")
      expect { nx.configure }.to nap(5)
    end

    it "leaves a recovery that ended while Postgres was started to wait_recovery_completion" do
      pitr_resource = create_postgres_resource(project:, location_id:)
      pitr_resource.update(restore_target: Time.now)
      pitr_server = create_postgres_server(resource: pitr_resource, timeline: postgres_timeline, timeline_access: "fetch", is_representative: true)
      pitr_nx = described_class.new(pitr_server.strand)
      pitr_nx.incr_initial_provisioning
      log = "LOG:  database system is ready to accept read-only connections\n"
      stopped = false
      commands = []
      allow(pitr_nx.postgres_server).to receive(:configure_hash).and_return({})
      allow(pitr_nx.postgres_server).to receive(:postgres_stopped?) { stopped }
      allow(pitr_nx.vm.sshable).to receive(:_cmd) do |command, **|
        commands << command
        case command
        when "common/bin/daemonizer2 check configure_postgres" then "Failed"
        when /pg_log/ then log
        else ""
        end
      end

      expect { pitr_nx.configure }.to nap(5)
      stopped = true
      expect { pitr_nx.configure }.to nap(5)
      expect(commands.grep(/run configure_postgres/).count).to eq(2)

      log += "FATAL:  recovery ended before configured recovery target was reached\n"
      expect { pitr_nx.configure }.to hop("wait_recovery_completion")
      expect(commands.last).to eq("common/bin/daemonizer2 clean configure_postgres")
    end

    it "configures a standby again however its recovery ended" do
      server
      standby = create_postgres_server(resource: postgres_resource, timeline: postgres_timeline, is_representative: false)
      standby_nx = described_class.new(standby.strand)
      standby_nx.incr_initial_provisioning
      expect(standby_nx.postgres_server).to receive(:configure_hash).and_return({})
      expect(standby_nx.postgres_server).not_to receive(:postgres_stopped?)
      expect(standby_nx.vm.sshable).to receive(:_cmd).with("common/bin/daemonizer2 check configure_postgres").and_return("Failed")
      expect(standby_nx.vm.sshable).to receive(:_cmd).with(/run configure_postgres/, anything)
      expect { standby_nx.configure }.to nap(5)
    end

    it "handles use_physical_slot semaphore" do
      expect(server).to receive(:configure_hash).and_return("dummy-configure-hash")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check configure_postgres").and_return("NotStarted")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 run configure_postgres sudo postgres/bin/configure 18", {log: true, stdin: JSON.generate("dummy-configure-hash")})
      server.incr_use_physical_slot
      expect { nx.configure }.to nap(5)
      expect(server.use_physical_slot_set?).to be true
      expect(server.physical_slot_ready_id).to eq server.id
    end

    it "hops to update_superuser_password if configure command is succeeded during the initial provisioning and if the server is primary" do
      nx.incr_initial_provisioning
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean configure_postgres").and_return("Succeeded")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check configure_postgres").and_return("Succeeded")
      expect { nx.configure }.to hop("update_superuser_password")
    end

    it "hops to wait_catch_up if configure command is succeeded during the initial provisioning and if the server is standby" do
      server
      standby = create_postgres_server(resource: postgres_resource, timeline: postgres_timeline, is_representative: false)
      standby_nx = described_class.new(standby.strand)
      standby_sshable = standby_nx.postgres_server.vm.sshable
      standby_nx.incr_initial_provisioning
      expect(standby_sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean configure_postgres").and_return("Succeeded")
      expect(standby_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check configure_postgres").and_return("Succeeded")
      expect { standby_nx.configure }.to hop("wait_catch_up")
    end

    it "hops to wait_recovery_completion if configure command is succeeded during the initial provisioning and if the server is doing pitr" do
      pitr_resource = create_postgres_resource(project:, location_id:)
      pitr_resource.update(restore_target: Time.now)
      pitr_server = create_postgres_server(resource: pitr_resource, timeline: postgres_timeline, timeline_access: "fetch", is_representative: true)
      pitr_nx = described_class.new(pitr_server.strand)
      pitr_sshable = pitr_nx.postgres_server.vm.sshable
      pitr_nx.incr_initial_provisioning
      expect(pitr_sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean configure_postgres").and_return("Succeeded")
      expect(pitr_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check configure_postgres").and_return("Succeeded")
      expect { pitr_nx.configure }.to hop("wait_recovery_completion")
    end

    it "hops to wait for primaries if configure command is succeeded at times other than the initial provisioning" do
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean configure_postgres").and_return("Succeeded")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check configure_postgres").and_return("Succeeded")
      expect { nx.configure }.to hop("wait")
    end

    it "hops to wait_catch_up for standbys if configure command succeeds at times other than the initial provisioning" do
      server
      standby = create_postgres_server(resource: postgres_resource, timeline: postgres_timeline, is_representative: false)
      standby_nx = described_class.new(standby.strand)
      standby_nx.postgres_server.update(synchronization_status: "catching_up")
      standby_sshable = standby_nx.postgres_server.vm.sshable
      expect(standby_sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean configure_postgres").and_return("Succeeded")
      expect(standby_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check configure_postgres").and_return("Succeeded")
      expect { standby_nx.configure }.to hop("wait_catch_up")
    end

    it "hops to wait_catch_up for read replicas if configure command succeeds" do
      replica_resource = create_read_replica_resource(parent: postgres_resource)
      replica_server = create_postgres_server(resource: replica_resource, timeline: postgres_timeline, timeline_access: "fetch", is_representative: true)
      replica_nx = described_class.new(replica_server.strand)
      replica_sshable = replica_nx.postgres_server.vm.sshable
      replica_nx.incr_initial_provisioning
      expect(replica_sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean configure_postgres").and_return("Succeeded")
      expect(replica_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check configure_postgres").and_return("Succeeded")
      expect { replica_nx.configure }.to hop("wait_catch_up")
    end

    it "updates use_physical_slot semaphores on standbys when primary configured" do
      standby_nx = create_standby_nexus(prime_sshable: false)
      standby_nx.postgres_server.update(synchronization_status: "ready")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean configure_postgres").and_return("Succeeded")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check configure_postgres").and_return("Succeeded")
      expect { nx.configure }.to hop("wait")
      expect(standby_nx.postgres_server.use_physical_slot_set?(cached: false)).to be true
      expect(standby_nx.postgres_server.configure_set?).to be true
    end

    it "does not update use_physical_slot semaphores on standbys when standby configured" do
      standby_nx = create_standby_nexus(prime_sshable: false)
      standby_nx.postgres_server.update(synchronization_status: "ready")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean configure_postgres").and_return("Succeeded")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check configure_postgres").and_return("Succeeded")
      nx.postgres_server.timeline_access = "fetch"
      expect { nx.configure }.to hop("wait")
      expect(standby_nx.postgres_server.use_physical_slot_set?(cached: false)).to be false
      expect(standby_nx.postgres_server.configure_set?).to be false
    end

    it "naps if script return unknown status" do
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check configure_postgres").and_return("Unknown")
      expect { nx.configure }.to nap(5)
    end
  end

  describe "tracking synchronous standbys" do
    let(:standby1) { create_standby }
    let(:standby2) { create_standby }

    before do
      enable_sync_replication
      standby1
    end

    def expect_configure(state, synchronous_standby_names: nil)
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check configure_postgres").and_return(state)
      return unless synchronous_standby_names

      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 run configure_postgres sudo postgres/bin/configure 18", {log: true, stdin: /"synchronous_standby_names":"'ANY 1 \(#{synchronous_standby_names.map(&:ubid).join(",")}\)'"/})
    end

    def expect_flushed(standbys, lsn, result)
      names = standbys.map(&:ubid).sort_by { UBID.to_uuid(it) }
      expect(server).to receive(:_run_query).with(
        "SELECT \"application_name\" FROM \"pg_stat_replication\" WHERE ((\"application_name\" IN (#{names.map { "'#{it}'" }.join(", ")})) AND (\"sync_state\" IN ('sync', 'quorum')) AND (\"flush_lsn\" >= '#{lsn}'))",
        user: "postgres", dbname: "postgres",
      ).and_return(result)
    end

    it "commits what may hold acknowledged commits before it changes synchronous_standby_names" do
      server.update(synchronous_standby_ids: Sequel.pg_array([standby1.id], :uuid))
      standby2

      expect_configure("NotStarted")
      expect { nx.configure }.to nap(0)
      expect(server.synchronous_standby_ids).to contain_exactly(standby1.id, standby2.id)
      expect(nx.pending_synchronous_standby_ids).to be_nil

      expect_configure("NotStarted", synchronous_standby_names: resource_standbys)
      expect { nx.configure }.to nap(5)
    end

    it "keeps counting a standby that leaves the set until another one has everything it may have acknowledged alone" do
      server.update(synchronous_standby_ids: Sequel.pg_array([standby1.id, standby2.id], :uuid))
      standby2.update(synchronization_status: "catching_up")

      expect_configure("NotStarted")
      expect { nx.configure }.to nap(0)
      expect(server.synchronous_standby_ids).to contain_exactly(standby1.id, standby2.id)

      expect(server).to receive(:_run_query).with("SELECT pg_current_wal_lsn()", user: "postgres", dbname: "postgres").and_return("0/5000000")
      expect_flushed([standby1], "0/5000000", "")
      expect { nx.wait }.to nap(5)
      expect(server.synchronous_standby_ids).to contain_exactly(standby1.id, standby2.id)

      expect_flushed([standby1], "0/5000000", standby1.ubid)
      expect { nx.wait }.to nap(6 * 60 * 60)
      expect(server.synchronous_standby_ids).to eq([standby1.id])
      expect(nx.pending_synchronous_standby_ids).to be_nil
    end

    it "lets a standby whose deletion was requested leave once another one has everything it may have acknowledged alone" do
      server.update(synchronous_standby_ids: Sequel.pg_array([standby1.id, standby2.id], :uuid))
      standby2.incr_destroy

      expect_configure("NotStarted")
      expect { nx.configure }.to nap(0)
      expect_configure("NotStarted", synchronous_standby_names: [standby1])
      expect { nx.configure }.to nap(5)
      expect(server.synchronous_standby_ids).to contain_exactly(standby1.id, standby2.id)

      expect(server).to receive(:_run_query).with("SELECT pg_current_wal_lsn()", user: "postgres", dbname: "postgres").and_return("0/5000000")
      expect_flushed([standby1], "0/5000000", "")
      expect { nx.wait }.to nap(5)
      expect(server.synchronous_standby_ids).to contain_exactly(standby1.id, standby2.id)

      expect_flushed([standby1], "0/5000000", standby1.ubid)
      expect { nx.wait }.to nap(6 * 60 * 60)
      expect(server.synchronous_standby_ids).to eq([standby1.id])
    end

    it "goes on waiting for the only ready standby although its deletion was requested" do
      server.update(synchronous_standby_ids: Sequel.pg_array([standby1.id], :uuid))
      standby1.incr_destroy

      expect_configure("NotStarted", synchronous_standby_names: [standby1])
      expect { nx.configure }.to nap(5)
      expect(server.synchronous_standby_ids).to eq([standby1.id])
    end

    it "does not claim that a standby has the acknowledged commits before it has caught up with them" do
      expect_configure("NotStarted")
      expect { nx.configure }.to nap(0)
      expect(server.synchronous_standby_ids).to be_nil
      expect(nx.pending_synchronous_standby_ids).to eq([standby1.id])
    end

    it "forgets the standbys before commits stop waiting for them" do
      server.update(synchronous_standby_ids: Sequel.pg_array([standby1.id], :uuid))
      postgres_resource.update(ha_type: PostgresResource::HaType::ASYNC)

      expect_configure("NotStarted")
      expect { nx.configure }.to nap(0)
      expect(server.synchronous_standby_ids).to be_nil
      expect(nx.pending_synchronous_standby_ids).to be_nil
    end

    it "claims nothing if the customer sets synchronous_standby_names" do
      server.update(synchronous_standby_ids: Sequel.pg_array([standby1.id], :uuid))
      postgres_resource.update(user_config: {"synchronous_standby_names" => ""})

      expect_configure("NotStarted")
      expect { nx.configure }.to nap(0)
      expect(server.synchronous_standby_ids).to be_nil
    end

    it "tracks nothing on a standby" do
      standby_nx = described_class.new(standby1.strand)
      expect(standby_nx.postgres_server.vm.sshable).to receive(:_cmd).and_return("NotStarted", "").twice
      expect { standby_nx.configure }.to nap(5)
      expect(standby_nx.pending_synchronous_standby_ids).to be_nil
    end

    it "retries the confirmation if the primary cannot be reached" do
      nx.pending_synchronous_standby_ids = [standby1.id]
      expect(server).to receive(:_run_query).and_raise(Errno::ECONNREFUSED)
      expect { nx.wait }.to nap(5)
      expect(server.synchronous_standby_ids).to be_nil
    end

    it "configures a primary whose synchronous standbys are not known yet" do
      expect { nx.wait }.to hop("configure")
    end

    def resource_standbys
      server.resource.servers.reject(&:is_representative)
    end
  end

  describe "#update_superuser_password" do
    def password_update_sql_matcher
      satisfy { |sql|
        lines = sql.split("\n")
        lines.size == 4 &&
          lines[0] == "BEGIN;" &&
          lines[1] == "SET LOCAL log_statement = 'none';" &&
          lines[2].start_with?("ALTER ROLE postgres WITH PASSWORD 'SCRAM-SHA-256$") &&
          lines[2].end_with?("';") &&
          lines[3] == "COMMIT;"
      }
    end

    it "updates password and hops to run_post_installation_script during initial provisioning" do
      nx.incr_initial_provisioning
      expect(sshable).to receive(:_cmd).with(
        "PGOPTIONS='-c statement_timeout=60s' psql -U postgres -d postgres -t --csv -v 'ON_ERROR_STOP=1'",
        hash_including(stdin: password_update_sql_matcher),
      ).and_return("")
      expect { nx.update_superuser_password }.to hop("run_post_installation_script")
    end

    it "updates password and hops to wait at times other than the initial provisioning" do
      expect(sshable).to receive(:_cmd).with(
        "PGOPTIONS='-c statement_timeout=60s' psql -U postgres -d postgres -t --csv -v 'ON_ERROR_STOP=1'",
        hash_including(stdin: password_update_sql_matcher),
      ).and_return("")
      expect { nx.update_superuser_password }.to hop("wait")
    end
  end

  describe "#run_post_installation_script" do
    it "hops to wait when succeeded" do
      expect(sshable).to receive(:d_check).with("post_installation_script").and_return("Succeeded")
      expect { nx.run_post_installation_script }.to hop("wait")
    end

    it "starts the post installation script when not started" do
      expect(sshable).to receive(:d_check).with("post_installation_script").and_return("NotStarted")
      expect(sshable).to receive(:d_run).with("post_installation_script", "sudo", "postgres/bin/post-installation-script")
      expect { nx.run_post_installation_script }.to nap(1)
    end

    it "starts the post installation script when failed" do
      expect(sshable).to receive(:d_check).with("post_installation_script").and_return("Failed")
      expect(sshable).to receive(:d_run).with("post_installation_script", "sudo", "postgres/bin/post-installation-script")
      expect { nx.run_post_installation_script }.to nap(1)
    end

    it "naps when the post installation script is still running" do
      expect(sshable).to receive(:d_check).with("post_installation_script").and_return("InProgress")
      expect { nx.run_post_installation_script }.to nap(1)
    end
  end

  describe "#wait_catch_up" do
    it "gives a standby that was cut off its archive back, as the new primary may not have all it needs" do
      standby = create_standby(label: "wait_catch_up", synchronization_status: "catching_up")
      standby.incr_old_primary_blocked
      standby_nx = described_class.new(standby.strand)
      expect(standby_nx.vm.sshable).to receive(:_cmd).with(/\Agrep -qxF .* && sudo rm -f .*210-cut-off.conf/, timeout: 10).and_return("")
      expect(standby_nx.resource.representative_server.vm.sshable).to receive(:_cmd).with(/psql/, stdin: /"state" = 'streaming'/).and_return("standby\n")
      expect_postgres_unit(standby_nx, "active")
      expect(standby_nx.vm.sshable).to receive(:_cmd).with(/\Adf /).and_return("5\n")
      expect { standby_nx.wait_catch_up }.to nap(5)
      expect(standby.old_primary_blocked_set?(cached: false)).to be false
    end

    it "hops a catching up standby to configure when configure is set" do
      standby_nx = create_standby_nexus
      standby_nx.postgres_server.update(synchronization_status: "catching_up")
      standby_nx.incr_configure
      expect { standby_nx.wait_catch_up }.to hop("configure")
      expect(Semaphore.where(strand_id: standby_nx.postgres_server.id, name: "configure").count).to eq(0)
    end

    it "follows the new primary if another standby was promoted while it asked the old one" do
      enable_sync_replication
      promoted = create_standby
      standby = create_standby(label: "wait_catch_up", synchronization_status: "catching_up")
      standby_nx = described_class.new(standby.strand)
      expect(standby_nx.postgres_server).to receive(:lsn_caught_up).and_return(true)
      expect(standby_nx.resource.representative_server).to receive(:streaming_to?) do
        PostgresServer[server.id].update(is_representative: false, timeline_access: "fetch", synchronization_status: "catching_up")
        PostgresServer[promoted.id].update(is_representative: true, timeline_access: "push")
        PostgresServer[standby.id].incr_configure
        true
      end

      expect { standby_nx.wait_catch_up }.to nap(0)
      expect(standby.reload.synchronization_status).to eq("catching_up")
      expect(Semaphore.where(strand_id: [server.id, promoted.id])).to be_empty
      expect { described_class.new(standby.strand.reload).wait_catch_up }.to hop("configure")
    end

    it "keeps a read replica catching up and leaves configure for wait" do
      replica_resource = create_read_replica_resource(parent: postgres_resource)
      replica_server = create_postgres_server(resource: replica_resource, timeline: postgres_timeline, timeline_access: "fetch", is_representative: true)
      replica_server.update(synchronization_status: "catching_up")
      replica_nx = described_class.new(replica_server.strand)
      replica_nx.incr_configure
      expect(replica_nx.postgres_server).to receive(:lsn_caught_up).and_return(true)
      expect { replica_nx.wait_catch_up }.to hop("wait")
      expect(Semaphore.where(strand_id: replica_server.id, name: "configure").count).to eq(1)
    end

    it "looks at a read replica every 30 seconds" do
      postgres_server
      replica_resource = create_read_replica_resource(parent: postgres_resource)
      replica_server = create_postgres_server(resource: replica_resource, timeline: postgres_timeline, timeline_access: "fetch", is_representative: true)
      replica_server.update_last_known_lsn("0/1000000")
      replica_nx = described_class.new(replica_server.strand)
      expect_postgres_unit(replica_nx, "active")
      expect { replica_nx.wait_catch_up }.to nap(30)

      refresh_frame(replica_nx, new_values: {"starting_stopped_postgres" => true})
      expect(replica_nx.vm.sshable).to receive(:d_check).with("postgres_restart").and_return("InProgress")
      expect { replica_nx.wait_catch_up }.to nap(5)
    end

    it "naps if the lag is too high and extends deadline when lsn progresses" do
      expect(server).to receive(:lsn_caught_up).and_return(false)
      expect_postgres_unit(nx, "active")
      expect(server).to receive(:last_known_lsn).and_return("0/1000000")
      expect(nx).to receive(:register_deadline).with("wait", 10 * 60, allow_extension: 24 * 60 * 60, message: "finish catching up")
      expect { nx.wait_catch_up }.to nap(5)
      expect(nx.strand.stack.first["previous_lsn"]).to eq("0/1000000")
    end

    it "naps without extending deadline when lsn has not progressed" do
      refresh_frame(nx, new_values: {"previous_lsn" => "0/1000000"})
      expect(server).to receive(:lsn_caught_up).and_return(false)
      expect_postgres_unit(nx, "active")
      expect(server).to receive(:last_known_lsn).and_return("0/1000000")
      expect(server).to receive(:lsn_diff).with("0/1000000", "0/1000000").and_return(0)
      expect(nx).not_to receive(:register_deadline)
      expect { nx.wait_catch_up }.to nap(5)
    end

    it "extends deadline based on disk growth when no lsn has been recorded yet" do
      expect(server).to receive(:lsn_caught_up).and_return(false)
      expect_postgres_unit(nx, "active")
      expect(server).to receive(:last_known_lsn).and_return(nil)
      expect(server).to receive(:data_disk_usage).and_return(1024)
      expect(nx).to receive(:register_deadline).with("wait", 10 * 60, allow_extension: 24 * 60 * 60, message: "finish catching up")
      expect { nx.wait_catch_up }.to nap(5)
      expect(nx.strand.stack.first["previous_disk_usage"]).to eq(1024)
    end

    it "naps without extending deadline when no lsn is available and disk has not grown" do
      refresh_frame(nx, new_values: {"previous_disk_usage" => 1024})
      expect(server).to receive(:lsn_caught_up).and_return(false)
      expect_postgres_unit(nx, "active")
      expect(server).to receive(:last_known_lsn).and_return(nil)
      expect(server).to receive(:data_disk_usage).and_return(1024)
      expect(nx).not_to receive(:register_deadline)
      expect { nx.wait_catch_up }.to nap(5)
    end

    it "starts Postgres again if it has stopped, and goes on once that is complete" do
      standby_nx = create_standby_nexus
      server.update_last_known_lsn("1/0")
      standby_nx.postgres_server.update_last_known_lsn("0/0")
      expect_postgres_unit(standby_nx, "failed", "active", "active", "active", "active")
      expect { standby_nx.wait_catch_up }.to nap(0)
      expect(standby_nx.vm.sshable).to receive(:d_check).with("postgres_restart").and_return("NotStarted", "InProgress", "Succeeded")
      expect(standby_nx.vm.sshable).to receive(:d_run).with("postgres_restart", "sudo", "postgres/bin/restart", server.version)
      2.times { expect { standby_nx.wait_catch_up }.to nap(5) }
      expect(standby_nx.vm.sshable).to receive(:d_clean).with("postgres_restart")
      expect { standby_nx.wait_catch_up }.to nap(5)
      expect(standby_nx.starting_stopped_postgres).to be_nil
      expect(standby_nx.previous_lsn).to eq("0/0")
    end

    context "when the representative server disk is almost full" do
      let(:standby_nx) { create_standby_nexus }

      before do
        server.update_last_known_lsn("1/0")
        standby_nx.postgres_server.update_last_known_lsn("0/0")
        server.disk_usage_monitor_ds.delete
        DB[:postgres_disk_usage_monitor].insert(postgres_server_id: server.id, data_disk_usage_percent: 95, observed_at: Time.now)
      end

      it "stops extending the deadline after 2 hours" do
        refresh_frame(standby_nx, new_values: {"deadline_start" => (Time.now - 2 * 60 * 60 - 1).to_s})
        expect_postgres_unit(standby_nx, "active")
        expect { standby_nx.wait_catch_up }.to nap(5)
        frame = standby_nx.strand.stack.first
        expect(Time.new(frame["deadline_at"])).to be < Time.now
        expect(frame["deadline_message"]).to eq("finish catching up (representative server disk 95% full)")
      end

      it "extends the deadline for up to a day when the disk has room" do
        server.disk_usage_monitor_ds.update(data_disk_usage_percent: 94)
        refresh_frame(standby_nx, new_values: {"deadline_start" => (Time.now - 2 * 60 * 60 - 1).to_s})
        expect_postgres_unit(standby_nx, "active")
        expect { standby_nx.wait_catch_up }.to nap(5)
        frame = standby_nx.strand.stack.first
        expect(Time.new(frame["deadline_at"])).to be > Time.now + 9 * 60
        expect(frame["deadline_message"]).to eq("finish catching up")
      end
    end

    it "sets the synchronization_status and hops to wait_synchronization for sync replication" do
      expect(server).to receive(:lsn_caught_up).and_return(true)
      postgres_resource.update(ha_type: PostgresResource::HaType::SYNC)
      expect { nx.wait_catch_up }.to hop("wait_synchronization")
      expect(server.reload.synchronization_status).to eq("ready")
      expect(Semaphore.where(strand_id: server.id, name: "configure").count).to eq(1)
    end

    it "sets the synchronization_status and hops to wait for async replication" do
      expect(server).to receive(:lsn_caught_up).and_return(true)
      postgres_resource.update(ha_type: PostgresResource::HaType::ASYNC)
      expect { nx.wait_catch_up }.to hop("wait")
      expect(server.reload.synchronization_status).to eq("ready")
      expect(Semaphore.where(strand_id: server.id, name: "configure").count).to eq(1)
    end

    it "hops to wait if replica and caught up, staying in catching_up status" do
      replica_resource = create_read_replica_resource(parent: postgres_resource)
      replica_server = create_postgres_server(resource: replica_resource, timeline: postgres_timeline, timeline_access: "fetch", is_representative: true)
      replica_server.update(synchronization_status: "catching_up")
      replica_nx = described_class.new(replica_server.strand)
      expect(replica_nx.postgres_server).to receive(:lsn_caught_up).and_return(true)
      expect { replica_nx.wait_catch_up }.to hop("wait")
      expect(replica_nx.postgres_server.reload.synchronization_status).to eq("catching_up")
    end
  end

  describe "a standby that may have diverged from the primary" do
    let(:standby) { create_standby(label: "wait_catch_up", synchronization_status: "catching_up") }
    let(:standby_nx) { described_class.new(standby.strand) }

    before do
      enable_sync_replication
      server.update_last_known_lsn("0/32000100")
      standby.update_last_known_lsn("0/32000000")
    end

    def expect_primary(state, history: nil, nx: standby_nx)
      primary_sshable = nx.resource.representative_server.vm.sshable
      expect(primary_sshable).to receive(:_cmd).with(/psql/, stdin: /"application_name" = '#{standby.ubid}'.*"state" = 'streaming'/).and_return((state == "streaming") ? "#{standby.ubid}\n" : "")
      expect(primary_sshable).to receive(:_cmd).with(/psql/, stdin: /pg_read_file/, timeout: 5).and_return("0000000A,\"9\t#{history}\tno recovery target specified\n\"\n") if history
    end

    def expect_replayed(lsn)
      expect(standby_nx.postgres_server.vm.sshable).to receive(:_cmd).with(/psql/, stdin: /pg_last_wal_replay_lsn\(\), \(SELECT max/, timeout: 5).and_return("#{lsn},00000009\n")
    end

    it "is recycled instead of becoming ready, although its LSN looks caught up" do
      expect_postgres_unit(standby_nx, "active")
      expect_primary("startup", history: "0/31FFFF88")
      expect_replayed("0/32000000")
      expect { standby_nx.wait_catch_up }.to nap(5)
      expect(standby.reload.synchronization_status).to eq("catching_up")
      expect(standby.recycle_unavailable_server_set?).to be true
      expect(server.configure_set?(cached: false)).to be true
      expect(standby.needs_recycling?).to be true
    end

    it "is not recycled while it has not replayed past the fork, but does not become ready without streaming either" do
      expect_postgres_unit(standby_nx, "active")
      expect_primary("startup", history: "0/32000000")
      expect_replayed("0/32000000")
      expect { standby_nx.wait_catch_up }.to nap(5)
      expect(standby.reload.synchronization_status).to eq("catching_up")
      expect(standby.recycle_unavailable_server_set?).to be false
    end

    it "is not checked again once it is being recycled" do
      standby.incr_recycle_unavailable_server
      expect_primary("startup")
      expect(standby_nx.postgres_server.vm.sshable).not_to receive(:_cmd)
      expect { standby_nx.wait_catch_up }.to nap(5)
    end

    it "becomes ready once the primary streams to it" do
      expect_primary("streaming")
      expect { standby_nx.wait_catch_up }.to hop("wait_synchronization")
      expect(standby.reload.synchronization_status).to eq("ready")
    end

    it "becomes ready without the primary if that was lost after it had streamed to the standby" do
      postgres_resource.update(ha_type: PostgresResource::HaType::ASYNC)
      standby.update_last_known_lsn("0/1000000")
      expect_postgres_unit(standby_nx, "active", "active")
      expect_primary("streaming")
      expect_primary("streaming")
      2.times { expect { standby_nx.wait_catch_up }.to nap(5) }

      standby.update_last_known_lsn("0/32000000")
      expect(standby_nx.resource.representative_server.vm.sshable).to receive(:_cmd).and_raise(Errno::ECONNREFUSED)
      expect { standby_nx.wait_catch_up }.to hop("wait")
      expect(standby.reload.synchronization_status).to eq("ready")
    end

    it "is recycled from wait_synchronization" do
      standby.update(synchronization_status: "ready")
      expect_postgres_unit(standby_nx, "active")
      expect(standby_nx.resource.representative_server.vm.sshable).to receive(:_cmd).with(/psql/, stdin: /sync_state/).and_return("")
      expect_primary("startup", history: "0/31FFFF88")
      expect_replayed("0/32000000")
      expect { standby_nx.wait_synchronization }.to nap(30)
      expect(standby.reload.synchronization_status).to eq("catching_up")
    end

    it "keeps catching up if the primary cannot be asked" do
      expect(standby_nx.resource.representative_server.vm.sshable).to receive(:_cmd).and_raise(Errno::ECONNREFUSED).twice
      expect_postgres_unit(standby_nx, "active")
      expect { standby_nx.wait_catch_up }.to nap(5)
      expect(standby.recycle_unavailable_server_set?).to be false
    end
  end

  describe "#wait_catch_up during a failover" do
    let(:standby_nx) { described_class.new(create_standby(label: "wait_catch_up", synchronization_status: "catching_up").strand) }

    it "leaves for a take over without asking the primary, and comes back if that is abandoned" do
      expect(standby_nx.resource.representative_server.vm.sshable).not_to receive(:_cmd)
      standby_nx.incr_unplanned_take_over
      expect { standby_nx.wait_catch_up }.to hop("wait")
      expect { standby_nx.abandon_take_over }.to hop("wait_catch_up")
    end

    it "leaves for a take over that an operator forces" do
      standby_nx.incr_force_take_over
      expect { standby_nx.wait_catch_up }.to hop("wait")
    end
  end

  describe "#wait_synchronization" do
    let(:standby_nx) { @standby_nx }
    let(:representative_sshable) { @representative_sshable }

    before do
      @standby_nx, @representative_sshable = create_standby_nexus(prime_sshable: true)
    end

    it "leaves for a take over without asking the primary, which may be unreachable" do
      expect(representative_sshable).not_to receive(:_cmd)
      ["unplanned_take_over", "force_take_over"].each do |semaphore|
        Semaphore.where(strand_id: standby_nx.strand.id).delete
        standby_nx.postgres_server.send(:"incr_#{semaphore}")
        nexus = described_class.new(Strand[standby_nx.strand.id])
        expect { nexus.wait_synchronization }.to hop("wait")
      end
    end

    it "hops to wait if the primary cannot be reached, so that the standby can replace it" do
      expect(representative_sshable).to receive(:_cmd).and_raise(Errno::ECONNREFUSED)
      expect { standby_nx.wait_synchronization }.to hop("wait")
    end

    it "hops to configure before checking replication after a failover" do
      standby_nx.postgres_server.update(synchronization_status: "catching_up")
      standby_nx.incr_configure
      expect(representative_sshable).not_to receive(:_cmd)
      expect { standby_nx.wait_synchronization }.to hop("configure")
      expect(Semaphore.where(strand_id: standby_nx.postgres_server.id, name: "configure").count).to eq(0)
    end

    it "keeps checking replication of a ready standby and leaves configure for wait" do
      standby_nx.postgres_server.update(synchronization_status: "ready")
      standby_nx.incr_configure
      expect(representative_sshable).to receive(:_cmd).with("PGOPTIONS='-c statement_timeout=60s' psql -U postgres -d postgres -t --csv -v 'ON_ERROR_STOP=1'", stdin: anything).and_return("quorum")
      expect { standby_nx.wait_synchronization }.to hop("wait")
      expect(Semaphore.where(strand_id: standby_nx.postgres_server.id, name: "configure").count).to eq(1)
    end

    it "hops to wait if sync replication is established" do
      expect(standby_nx).to receive(:register_deadline).with("wait", 5 * 60, message: "finish synchronization").twice
      expect(representative_sshable).to receive(:_cmd).with("PGOPTIONS='-c statement_timeout=60s' psql -U postgres -d postgres -t --csv -v 'ON_ERROR_STOP=1'", stdin: anything).and_return("quorum", "sync")
      expect { standby_nx.wait_synchronization }.to hop("wait")
      expect { standby_nx.wait_synchronization }.to hop("wait")
    end

    it "naps and registers a deadline while sync replication is not established" do
      expect(standby_nx).to receive(:register_deadline).with("wait", 5 * 60, message: "finish synchronization")
      expect(representative_sshable).to receive(:_cmd).with("PGOPTIONS='-c statement_timeout=60s' psql -U postgres -d postgres -t --csv -v 'ON_ERROR_STOP=1'", stdin: anything).and_return("")
      expect_postgres_unit(standby_nx, "active")
      expect { standby_nx.wait_synchronization }.to nap(30)
    end

    it "starts Postgres again if it has stopped, before it asks the primary the next time" do
      expect(representative_sshable).to receive(:_cmd).with(/psql/, stdin: /sync_state/).and_return("", "quorum")
      expect_postgres_unit(standby_nx, "failed", "active", "active")
      expect { standby_nx.wait_synchronization }.to nap(0)
      expect(standby_nx.vm.sshable).to receive(:d_check).with("postgres_restart").and_return("NotStarted", "Succeeded")
      expect(standby_nx.vm.sshable).to receive(:d_run).with("postgres_restart", "sudo", "postgres/bin/restart", server.version)
      expect { standby_nx.wait_synchronization }.to nap(5)
      expect(standby_nx.vm.sshable).to receive(:d_clean).with("postgres_restart")
      expect { standby_nx.wait_synchronization }.to hop("wait")
      expect(standby_nx.starting_stopped_postgres).to be_nil
    end

    it "is replaced if Postgres does not start because it has more WAL than the primary" do
      refresh_frame(standby_nx, new_values: {"starting_stopped_postgres" => true})
      expect(representative_sshable).to receive(:_cmd).with(/psql/, stdin: /pg_read_file/, timeout: 5).and_return("00000004,\"2\t0/3000000\tx\n\"\n")
      expect(standby_nx.vm.sshable).to receive(:_cmd).with(/psql/, stdin: /pg_last_wal_replay_lsn/, timeout: 5).and_raise(Sshable::SshError.new("psql", "", "", 2, nil))
      expect_postgres_unit(standby_nx, "failed", "failed")
      expect(standby_nx.vm.sshable).to receive(:_cmd).with(/pg_controldata/, timeout: 15).and_return("Minimum recovery ending location:     0/3000001\nMin recovery ending loc's timeline:   3\n")
      expect { standby_nx.wait_synchronization }.to nap(0)
      expect(standby_nx.postgres_server.recycle_unavailable_server_set?(cached: false)).to be true
    end

    it "leaves the stopped Postgres of a server alone that is about to be replaced" do
      standby_nx.incr_recycle_unavailable_server
      expect(representative_sshable).to receive(:_cmd).with(/psql/, stdin: /sync_state/).and_return("")
      expect(standby_nx.vm.sshable).not_to receive(:_cmd)
      expect { standby_nx.wait_synchronization }.to nap(30)
    end

    it "hops to wait_catch_up if replication is async and the standby is not ready" do
      standby_nx.postgres_server.update(synchronization_status: "catching_up")
      expect(representative_sshable).to receive(:_cmd).with("PGOPTIONS='-c statement_timeout=60s' psql -U postgres -d postgres -t --csv -v 'ON_ERROR_STOP=1'", stdin: anything).and_return("async")
      expect { standby_nx.wait_synchronization }.to hop("wait_catch_up")
    end

    it "naps briefly if replication is async but the standby is already ready" do
      standby_nx.postgres_server.update(synchronization_status: "ready")
      expect(representative_sshable).to receive(:_cmd).with("PGOPTIONS='-c statement_timeout=60s' psql -U postgres -d postgres -t --csv -v 'ON_ERROR_STOP=1'", stdin: anything).and_return("async")
      expect { standby_nx.wait_synchronization }.to nap(5)
    end

    it "naps without hopping back while a ready standby is only a potential sync candidate" do
      standby_nx.postgres_server.update(synchronization_status: "ready")
      expect(representative_sshable).to receive(:_cmd).with("PGOPTIONS='-c statement_timeout=60s' psql -U postgres -d postgres -t --csv -v 'ON_ERROR_STOP=1'", stdin: anything).and_return("potential")
      expect_postgres_unit(standby_nx, "active")
      expect { standby_nx.wait_synchronization }.to nap(30)
    end

    it "naps if sync replication is not established" do
      expect(representative_sshable).to receive(:_cmd).with("PGOPTIONS='-c statement_timeout=60s' psql -U postgres -d postgres -t --csv -v 'ON_ERROR_STOP=1'", stdin: anything).and_return("")
      expect_postgres_unit(standby_nx, "active")
      expect { standby_nx.wait_synchronization }.to nap(30)
    end
  end

  describe "#wait_recovery_completion" do
    it "naps and extends the deadline if replay is advancing while still in recovery" do
      expect(server).to receive(:_run_query).with("SELECT pg_is_in_recovery()", user: "postgres", dbname: "postgres").and_return("t")
      expect(server).to receive(:_run_query).with("SELECT pg_get_wal_replay_pause_state(), pg_last_wal_replay_lsn()", user: "postgres", dbname: "postgres").and_return("not paused,0/3000000")
      expect(nx).to receive(:register_deadline).with("wait", 10 * 60, allow_extension: 24 * 60 * 60, message: "finish recovery")
      expect { nx.wait_recovery_completion }.to nap(5)
      expect(nx.previous_lsn).to eq("0/3000000")
    end

    it "naps and extends the deadline if replay advanced past the previously seen lsn" do
      refresh_frame(nx, new_values: {"previous_lsn" => "0/2000000"})
      expect(server).to receive(:_run_query).with("SELECT pg_is_in_recovery()", user: "postgres", dbname: "postgres").and_return("t")
      expect(server).to receive(:_run_query).with("SELECT pg_get_wal_replay_pause_state(), pg_last_wal_replay_lsn()", user: "postgres", dbname: "postgres").and_return("not paused,0/3000000")
      expect(nx).to receive(:register_deadline).with("wait", 10 * 60, allow_extension: 24 * 60 * 60, message: "finish recovery")
      expect { nx.wait_recovery_completion }.to nap(5)
      expect(nx.previous_lsn).to eq("0/3000000")
    end

    it "naps without extending the deadline if replay is not advancing" do
      refresh_frame(nx, new_values: {"previous_lsn" => "0/3000000"})
      expect(server).to receive(:_run_query).with("SELECT pg_is_in_recovery()", user: "postgres", dbname: "postgres").and_return("t")
      expect(server).to receive(:_run_query).with("SELECT pg_get_wal_replay_pause_state(), pg_last_wal_replay_lsn()", user: "postgres", dbname: "postgres").and_return("not paused,0/3000000")
      expect(nx).not_to receive(:register_deadline)
      expect { nx.wait_recovery_completion }.to nap(5)
    end

    it "naps without extending the deadline if the replay lsn is not available yet" do
      expect(server).to receive(:_run_query).with("SELECT pg_is_in_recovery()", user: "postgres", dbname: "postgres").and_return("t")
      expect(server).to receive(:_run_query).with("SELECT pg_get_wal_replay_pause_state(), pg_last_wal_replay_lsn()", user: "postgres", dbname: "postgres").and_return("not paused,")
      expect(nx).not_to receive(:register_deadline)
      expect { nx.wait_recovery_completion }.to nap(5)
      expect(nx.previous_lsn).to be_nil
    end

    it "naps if it cannot connect to database due to recovery" do
      expect(server).to receive(:_run_query).with("SELECT pg_is_in_recovery()", user: "postgres", dbname: "postgres").and_raise(Sshable::SshError.new("", nil, "Consistent recovery state has not been yet reached.", nil, nil))
      expect { nx.wait_recovery_completion }.to nap(5)
    end

    it "raises error if it cannot connect to database due a problem other than to continueing recovery" do
      expect(server).to receive(:_run_query).with("SELECT pg_is_in_recovery()", user: "postgres", dbname: "postgres").and_raise(Sshable::SshError.new("", nil, "Bogus", nil, nil))
      expect { nx.wait_recovery_completion }.to raise_error(Sshable::SshError)
    end

    describe "when PostgreSQL stopped" do
      let(:log_command) { "sudo find /dat/18/data/pg_log/ -name 'postgresql-*.log' -printf '%T@ %p\\n' | sort -n | tail -n 1 | cut -d ' ' -f 2 | xargs -r sudo tail -n 200" }
      let(:config_path) { "/etc/postgresql/18/main/conf.d/200-recovery-end.conf" }
      let(:commands) { [] }
      let(:unit_state) { ["NotStarted"] }
      let(:log) { [ended_early_log("0/30170A0")] }
      let(:page) { Page.first(resource_id: server.id) }
      let(:fetch_command) { "sudo -u postgres wal-g wal-fetch 000000020000000400000000 /tmp/next-wal-000000020000000400000000 --config /etc/postgresql/wal-g.env 2>&1 && sudo rm -f /tmp/next-wal-000000020000000400000000" }
      let(:fetch_output) { ["ERROR: 2026/12/26 09:02:58.100000 Archive '000000020000000400000000' does not exist.\n"] }

      def ended_early_log(lsn)
        <<~LOG
          2026-12-26 09:02:29.000 UTC [27:4] LOG:  restored log file "0000000200000003000000FE" from archive
          2026-12-26 09:02:29.050 UTC [27:4] LOG:  restored log file "0000000200000003000000FF" from archive
          2026-12-26 09:02:29.100 UTC [27:5] LOG:  redo done at #{lsn} system usage: CPU: user: 0.00 s, system: 0.00 s, elapsed: 0.08 s
          2026-12-26 09:02:29.100 UTC [27:6] LOG:  last completed transaction was at log time 2026-12-26 09:02:26.278569+00
          2026-12-26 09:02:29.101 UTC [27:7] FATAL:  recovery ended before configured recovery target was reached
          2026-12-26 09:02:29.122 UTC [20:9] LOG:  database system is shut down
        LOG
      end

      before do
        server.update(version: "18", timeline_access: "fetch")
        allow(server).to receive(:_run_query).with("SELECT pg_is_in_recovery()", user: "postgres", dbname: "postgres")
          .and_raise(Sshable::SshError.new("", nil, "psql: error: connection to server on socket failed: No such file or directory\n\tIs the server running locally and accepting connections on that socket?", 2, nil))
        allow(sshable).to receive(:_cmd) do |command, stdin: nil, **|
          commands << [command, stdin].compact.join(" < ")
          case command
          when "sudo pg_ctlcluster 18 main status" then raise Sshable::SshError.new("", "", "", 3, nil)
          when "common/bin/daemonizer2 check postgres_restart" then unit_state.first
          when log_command then log.first
          when fetch_command then fetch_output.first ? raise(Sshable::SshError.new("wal-g", fetch_output.first, "", 1, nil)) : ""
          else ""
          end
        end
      end

      def expect_restart
        expect(commands.last).to eq("common/bin/daemonizer2 run postgres_restart sudo postgres/bin/restart 18")
      end

      it "raises if PostgreSQL is running" do
        expect(sshable).to receive(:_cmd).with("sudo pg_ctlcluster 18 main status").and_return("")
        expect { nx.wait_recovery_completion }.to raise_error(Sshable::SshError) { expect(it.stderr).to include("Is the server running") }
      end

      it "raises if the status cannot be determined" do
        expect(sshable).to receive(:_cmd).with("sudo pg_ctlcluster 18 main status").and_raise(Sshable::SshError.new("status", "", "", 1, nil))
        expect { nx.wait_recovery_completion }.to raise_error(Sshable::SshError) { expect(it.exit_code).to eq(1) }
      end

      it "raises if it stopped for a reason other than missing WAL" do
        log.replace(["FATAL:  could not write to file: No space left on device\n"])
        expect { nx.wait_recovery_completion }.to raise_error(Sshable::SshError) { expect(it.stderr).to include("Is the server running") }
        expect(nx.recovery_ended_since).to be_nil
      end

      it "waits for a restart in progress" do
        unit_state.replace(["InProgress"])
        expect { nx.wait_recovery_completion }.to nap(5)
        expect(commands.last).to eq("common/bin/daemonizer2 check postgres_restart")
      end

      it "restarts recovery with the same target while the missing WAL may still arrive" do
        expect { nx.wait_recovery_completion }.to nap(30)
        expect_restart
        expect(nx.recovery_ended_lsn).to eq("0/30170A0")
        expect(nx.recovery_ended_since).to be_within(5).of(Time.now.to_i)

        unit_state.replace(["Failed"])
        since = Time.now.to_i - 9 * 60
        nx.recovery_ended_since = since
        expect { nx.wait_recovery_completion }.to nap(30)
        expect(commands).to include("common/bin/daemonizer2 clean postgres_restart")
        expect(commands.grep(/200-recovery-end/)).to be_empty
        expect(nx.recovery_ended_since).to eq(since)
        expect(Page.count).to eq(0)
      end

      it "keeps waiting when more WAL arrived since the last attempt" do
        refresh_frame(nx, new_values: {"recovery_ended_lsn" => "0/2000000", "recovery_ended_since" => Time.now.to_i - 11 * 60})
        expect { nx.wait_recovery_completion }.to nap(30)
        expect(nx.recovery_ended_lsn).to eq("0/30170A0")
        expect(nx.recovery_ended_since).to be_within(5).of(Time.now.to_i)
      end

      it "settles for the end of the archive and reports the shortfall when no more WAL arrives" do
        restore_target = Time.utc(2026, 12, 26, 9, 30)
        server.resource.update(restore_target:)
        refresh_frame(nx, new_values: {"recovery_ended_lsn" => "0/30170A0", "recovery_ended_since" => Time.now.to_i - 11 * 60})
        expect { nx.wait_recovery_completion }.to nap(30)
        expect(commands).to include("sudo tee #{config_path} > /dev/null < recovery_target_time = ''\nrecovery_target_lsn = '0/30170A0'\n")
        expect_restart
        expect(page.severity).to eq("warning")
        expect(page.summary).to eq("#{server.ubid} restored to the end of the WAL archive, short of the restore target")
        expect(page.details.to_h).to include("ended_lsn" => "0/30170A0", "last_transaction_at" => "2026-12-26 09:02:26.278569+00")
      end

      it "does not take an archive that cannot be read for its end, however long that lasts" do
        fetch_output.replace(["ERROR: 2026/12/26 09:02:58.100000 dial tcp 10.0.0.1:9000: connect: connection refused\n"])
        refresh_frame(nx, new_values: {"recovery_ended_lsn" => "0/30170A0", "recovery_ended_since" => Time.now.to_i - 11 * 60})
        expect { nx.wait_recovery_completion }.to nap(30)
        expect_restart
        expect(nx.recovery_ended_since).to be_within(5).of(Time.now.to_i)
        expect(Page.count).to eq(0)

        nx.archive_silent_since -= 11 * 60
        nx.recovery_ended_since -= 11 * 60
        expect { nx.wait_recovery_completion }.to nap(30)
        expect(commands.grep(/200-recovery-end/)).to be_empty
        expect(page.summary).to eq("#{server.ubid} cannot read the WAL archive it is restored from")

        fetch_output.clear
        expect { nx.wait_recovery_completion }.to nap(30)
        expect(nx.archive_silent_since).to be_nil
        expect(page.resolve_set?).to be true
        expect(nx.recovery_ended_since).to be_within(5).of(Time.now.to_i)
        expect(commands.grep(/200-recovery-end/)).to be_empty
      end

      it "asks the store itself if no segment was restored" do
        log.replace(["FATAL:  could not locate required checkpoint record\n"])
        refresh_frame(nx, new_values: {"recovery_ended_since" => Time.now.to_i - 11 * 60})
        expect(server).to receive(:walg_credentials_ready?).and_return(false)
        expect { nx.wait_recovery_completion }.to nap(30)
        expect(nx.archive_silent_since).to be_within(5).of(Time.now.to_i)
        expect(Page.count).to eq(0)
      end

      it "pages and retries hourly when the backup cannot even become consistent" do
        log.replace(["FATAL:  WAL ends before consistent recovery point\n"])
        expect { nx.wait_recovery_completion }.to nap(30)
        nx.recovery_ended_since -= 11 * 60
        expect { nx.wait_recovery_completion }.to nap(60 * 60)
        expect(commands.grep(/200-recovery-end/)).to be_empty
        expect_restart
        expect(page.severity).to eq("error")
        expect(page.summary).to eq("#{server.ubid} cannot be restored, WAL is missing from the archive")
      end

      it "pages instead of guessing if the end of the WAL is unknown" do
        log.replace(["FATAL:  recovery ended before configured recovery target was reached\n"])
        refresh_frame(nx, new_values: {"recovery_ended_since" => Time.now.to_i - 11 * 60})
        expect { nx.wait_recovery_completion }.to nap(60 * 60)
        expect(commands.grep(/200-recovery-end/)).to be_empty
        expect(page.severity).to eq("error")
      end

      it "cleans up after recovery completes, once the restart finished" do
        refresh_frame(nx, new_values: {"recovery_ended_lsn" => "0/30170A0", "recovery_ended_since" => Time.now.to_i - 11 * 60, "archive_silent_since" => Time.now.to_i - 60})
        expect(server).to receive(:_run_query).with("SELECT pg_is_in_recovery()", user: "postgres", dbname: "postgres").and_return("f").twice
        unit_state.replace(["InProgress"])
        expect { nx.wait_recovery_completion }.to nap(5)

        unit_state.replace(["Succeeded"])
        expect(server).to receive(:switch_to_new_timeline)
        expect { nx.wait_recovery_completion }.to hop("configure")
        expect(commands.last(2)).to eq(["common/bin/daemonizer2 clean postgres_restart", "sudo rm -f #{config_path}"])
        expect(nx.recovery_ended_since).to be_nil
        expect(nx.recovery_ended_lsn).to be_nil
        expect(nx.archive_silent_since).to be_nil
      end
    end

    it "stops wal replay and switches to new timeline if it is still in recovery but wal replay is paused" do
      refresh_frame(nx, new_values: {"previous_lsn" => "0/3000000"})
      expect(server).to receive(:_run_query).with("SELECT pg_is_in_recovery()", user: "postgres", dbname: "postgres").and_return("t")
      expect(server).to receive(:_run_query).with("SELECT pg_get_wal_replay_pause_state(), pg_last_wal_replay_lsn()", user: "postgres", dbname: "postgres").and_return("paused,0/3000000")
      expect(server).to receive(:_run_query).with("SELECT pg_wal_replay_resume()", user: "postgres", dbname: "postgres")
      expect(server).to receive(:switch_to_new_timeline)

      expect { nx.wait_recovery_completion }.to hop("configure")
      expect(nx.previous_lsn).to be_nil
    end

    it "switches to new timeline if the recovery is completed" do
      expect(server).to receive(:_run_query).with("SELECT pg_is_in_recovery()", user: "postgres", dbname: "postgres").and_return("f")
      expect(server).to receive(:switch_to_new_timeline)
      expect { nx.wait_recovery_completion }.to hop("configure")
      expect(Semaphore.where(strand_id: server.id, name: "update_superuser_password").count).to eq(1)
    end
  end

  describe "#wait" do
    it "naps" do
      expect { nx.wait }.to nap(6 * 60 * 60)
    end

    it "hops to fence if fence is set" do
      nx.incr_fence
      expect { nx.wait }.to hop("fence")
    end

    it "hops to lockout if lockout is set" do
      nx.incr_lockout
      expect { nx.wait }.to hop("lockout")
    end

    it "sends the failover notification and clears the mode when the semaphore is set" do
      nx.incr_send_failover_notification
      nx.take_over_mode = "planned"
      expect(Util).to receive(:send_email).with(anything, "PostgreSQL Planned Maintenance: #{nx.resource.name}", hash_including(greeting: "Hello,"))

      expect { nx.wait }.to nap(6 * 60 * 60)

      expect(nx.take_over_mode).to be_nil
      expect(Semaphore.where(strand_id: st.id, name: "send_failover_notification").all).to be_empty
    end

    describe "on a server that is being upgraded" do
      let(:standby) { create_standby }
      let(:standby_nx) { described_class.new(Strand[standby.id]) }

      it "leaves requests that touch Postgres for later" do
        %w[configure restart refresh_certificates update_superuser_password checkup install_rhizome].each { standby.send(:"incr_#{it}") }
        expect(standby_nx.resource).to receive(:being_upgraded?).with(standby_nx.postgres_server).and_return(true)
        expect { standby_nx.wait }.to nap(5)
        expect(Semaphore.where(strand_id: standby.id).count).to eq(6)
      end

      it "still takes over if the primary is lost" do
        standby.incr_configure
        standby.incr_unplanned_take_over
        allow(standby_nx.resource).to receive(:being_upgraded?).and_return(true)
        expect { standby_nx.wait }.to hop("prepare_for_unplanned_take_over")
      end
    end

    it "keeps a server whose upgrade failed out of service, but does not delete it" do
      standby = create_standby(label: "wait_catch_up", synchronization_status: "catching_up")
      standby_nx = described_class.new(standby.strand)
      standby_nx.incr_upgrade_failed
      expect { standby_nx.wait_catch_up }.to hop("wait")
      standby.strand.update(label: "wait")
      expect(standby.reload.can_take_over_unplanned?).to be false
      expect(standby_nx.vm.sshable).to receive(:_cmd).with("echo disabled | sudo tee /etc/postgresql/*/main/start.conf > /dev/null && sudo sync /etc/postgresql/*/main/start.conf && sudo systemctl stop 'postgresql@*'", timeout: 60).and_return("")
      expect { standby_nx.wait }.to hop("wait_locked_out")
      standby.strand.update(label: "wait_locked_out")
      expect(postgres_server.failover_target).to be_nil
    end

    it "hops to prepare_for_unplanned_take_over if take_over is set" do
      nx.incr_unplanned_take_over
      expect(nx).to receive(:register_deadline).with("backfill_wal_archive", 5 * 60, message: "finish preparing for unplanned take over")
      expect { nx.wait }.to hop("prepare_for_unplanned_take_over")
    end

    it "hops to prepare_for_planned_take_over if take_over is set" do
      nx.incr_planned_take_over
      expect(nx).to receive(:register_deadline).with("backfill_wal_archive", 5 * 60, message: "finish preparing for planned take over")
      expect { nx.wait }.to hop("prepare_for_planned_take_over")
    end

    it "hops to refresh_certificates if refresh_certificates is set" do
      nx.incr_refresh_certificates
      expect { nx.wait }.to hop("refresh_certificates")
    end

    it "hops to update_superuser_password if update_superuser_password is set" do
      nx.incr_update_superuser_password
      expect { nx.wait }.to hop("update_superuser_password")
    end

    it "hops to unavailable if checkup is set and the server is not available" do
      nx.incr_checkup
      expect(nx).to receive(:available?).and_return(false)
      expect(nx).to receive(:register_deadline).with("wait", 5 * 60, message: "become available")
      expect { nx.wait }.to hop("unavailable")
    end

    it "naps if checkup is set but the server is available" do
      nx.incr_checkup
      expect(nx).to receive(:available?).and_return(true)
      expect { nx.wait }.to nap(6 * 60 * 60)
    end

    it "skips failover while restarting even if checkup is set and unavailable" do
      nx.incr_checkup
      nx.incr_restart
      expect(nx).not_to receive(:available?)
      expect(nx).to receive(:register_deadline).with("complete_restart", 2 * 60, message: "finish restarting")
      expect(nx).to receive(:daemonized_restart).and_return(false)
      expect { nx.wait }.to nap(1)
      expect(postgres_server.checkup_set?(cached: false)).to be false
    end

    it "hops to configure_metrics if configure_metrics is set" do
      nx.incr_configure_metrics
      expect(nx).to receive(:register_deadline).with("wait", 3 * 60, message: "finish configuring metrics")
      expect { nx.wait }.to hop("configure_metrics")
    end

    it "drains promotion before a queued password update" do
      nx.incr_promote_read_replica
      nx.incr_update_superuser_password
      expect(nx).to receive(:register_deadline).with("wait", 10 * 60, message: "finish promoting read replica")
      expect(server).to receive(:switch_to_new_timeline)
      expect { nx.wait }.to hop("promote_read_replica")
      expect(Semaphore.where(strand_id: server.id, name: "update_superuser_password").count).to eq(1)
    end

    it "hops to promote_read_replica if promote_read_replica is set" do
      nx.incr_promote_read_replica
      expect(nx).to receive(:register_deadline).with("wait", 10 * 60, message: "finish promoting read replica")
      expect(server).to receive(:switch_to_new_timeline)
      expect { nx.wait }.to hop("promote_read_replica")
    end

    it "hops to configure_logs if configure_logs is set" do
      nx.incr_configure_logs
      expect(nx).to receive(:register_deadline).with("wait", 3 * 60, message: "finish configuring logs")
      expect { nx.wait }.to hop("configure_logs")
    end

    it "hops to install_rhizome if install_rhizome is set" do
      nx.incr_install_rhizome
      expect(nx).to receive(:register_deadline).with("wait", 10 * 60, message: "finish installing rhizome")
      expect { nx.wait }.to hop("install_rhizome")
    end

    it "hops to configure if configure is set" do
      nx.incr_configure
      expect { nx.wait }.to hop("configure")
    end

    it "decrements and calls refresh_walg_credentials if refresh_walg_credentials is set" do
      nx.incr_refresh_walg_credentials
      expect(nx.postgres_server).to receive(:refresh_walg_credentials)
      expect { nx.wait }.to nap(6 * 60 * 60)
      expect(Semaphore.where(strand_id: postgres_server.id, name: "refresh_walg_credentials").count).to eq(0)
    end

    it "decrements and calls attach_s3_policy_if_needed + refresh_walg_credentials if configure_s3_new_timeline is set" do
      nx.incr_configure_s3_new_timeline
      expect(nx.postgres_server).to receive(:attach_s3_policy_if_needed)
      expect(nx.postgres_server).to receive(:refresh_walg_credentials)
      expect { nx.wait }.to nap(6 * 60 * 60)
      expect(Semaphore.where(strand_id: postgres_server.id, name: "configure_s3_new_timeline").count).to eq(0)
    end

    it "decrements restart and unregisters deadline if daemonized restart succeeds" do
      nx.incr_restart
      expect(nx).to receive(:register_deadline).with("complete_restart", 2 * 60, message: "finish restarting")
      expect(nx).to receive(:daemonized_restart).and_return(true)
      expect(nx).to receive(:unregister_deadline).with("complete_restart")
      expect { nx.wait }.to nap(1)
      expect(Semaphore.where(strand_id: postgres_server.id, name: "restart").count).to eq(0)
    end

    it "naps without decrementing restart if daemonized restart is not done yet" do
      nx.incr_restart
      expect(nx).to receive(:register_deadline).with("complete_restart", 2 * 60, message: "finish restarting")
      expect(nx).to receive(:daemonized_restart).and_return(false)
      expect { nx.wait }.to nap(1)
      expect(Semaphore.where(strand_id: postgres_server.id, name: "restart").count).to eq(1)
    end

    it "naps without restarting when applying restart-sensitive params would break replication" do
      create_postgres_server(resource: postgres_resource, timeline: postgres_timeline, is_representative: false)
      psql_command = "PGOPTIONS='-c statement_timeout=60s' psql -U postgres -d postgres -t --csv -v 'ON_ERROR_STOP=1'"
      settings_query = %(SELECT "name", "setting" FROM "pg_settings" WHERE ("name" IN ('max_connections', 'max_worker_processes', 'max_wal_senders', 'max_prepared_transactions', 'max_locks_per_transaction')))
      running_csv = PostgresServer::RESTART_SENSITIVE_PARAMS.zip([499, 8, 10, 0, 64]).map { |name, value| "#{name},#{value}" }.join("\n")
      standby = server.resource.servers.find { !it.is_representative }

      nx.incr_restart
      expect(nx).to receive(:register_deadline).with("complete_restart", 2 * 60, message: "finish restarting")
      expect(standby.vm.sshable).to receive(:_cmd).with(psql_command, stdin: settings_query).and_return(running_csv)
      expect(nx).not_to receive(:daemonized_restart)
      expect { nx.wait }.to nap(5)
      expect(Semaphore.where(strand_id: postgres_server.id, name: "restart").count).to eq(1)
    end

    describe "read replica" do
      let(:replica_resource) { create_read_replica_resource(parent: postgres_resource) }
      let(:replica_server_record) {
        create_postgres_server(resource: replica_resource, timeline: postgres_timeline, timeline_access: "fetch", is_representative: true)
      }
      let(:replica_nx) { described_class.new(replica_server_record.strand) }
      let(:replica_server) { replica_nx.postgres_server }

      it "checks if it was already lagging and the lag continues, if so, starts recycling" do
        expect(replica_server).to receive(:lsn_caught_up).and_return(false)
        expect(replica_server).to receive(:current_lsn).and_return("1/A")

        refresh_frame(replica_nx, new_frame: {"lsn" => "1/A"})
        expect(replica_server).to receive(:lsn_diff).with("1/A", "1/A").and_return(0)
        expect { replica_nx.wait }.to nap(60)
        expect(Semaphore.where(strand_id: replica_server.id, name: "recycle_lagging_read_replica").count).to eq(1)
      end

      it "does not increment recycle if it is incremented already" do
        replica_nx.incr_recycle_lagging_read_replica
        expect(replica_server).to receive(:lsn_caught_up).and_return(false)
        expect(replica_server).to receive(:current_lsn).and_return("1/A")

        refresh_frame(replica_nx, new_frame: {"lsn" => "1/A"})
        expect(replica_server).to receive(:lsn_diff).with("1/A", "1/A").and_return(0)
        expect { replica_nx.wait }.to nap(60)
        expect(Semaphore.where(strand_id: replica_server.id, name: "recycle_lagging_read_replica").count).to eq(1)
      end

      it "checks if it wasn't already lagging but the lag exists, if so, update the stack and nap" do
        expect(replica_server).to receive(:lsn_caught_up).and_return(false)
        expect(replica_server).to receive(:current_lsn).and_return("1/A")

        refresh_frame(replica_nx, new_frame: {})
        expect { replica_nx.wait }.to nap(900)
        expect(replica_nx.strand.stack[0]["lsn"]).to eq "1/A"
      end

      it "checks if there is no lag, simply naps" do
        expect(replica_server).to receive(:lsn_caught_up).and_return(true)
        expect { replica_nx.wait }.to nap(60)
      end

      it "checks if there was a lag, and it still exist but we are progressing, so, we update the stack and nap" do
        expect(replica_server).to receive(:lsn_caught_up).and_return(false)
        expect(replica_server).to receive(:current_lsn).and_return("1/A")

        refresh_frame(replica_nx, new_frame: {"lsn" => "1/9"})
        expect(replica_server).to receive(:lsn_diff).with("1/A", "1/9").and_return(1)
        expect(replica_nx).to receive(:decr_recycle_lagging_read_replica)
        expect { replica_nx.wait }.to nap(900)
        expect(replica_nx.strand.stack[0]["lsn"]).to eq "1/A"
      end
    end
  end

  describe "#wait when an operator forces a take over" do
    it "starts a forced take over on a standby" do
      standby_nx = create_standby_nexus
      standby_nx.incr_force_take_over
      expect { standby_nx.wait }.to hop("prepare_for_unplanned_take_over")
    end

    it "ignores a forced take over on the representative server" do
      nx.incr_force_take_over
      expect { nx.wait }.to nap(6 * 60 * 60)
    end
  end

  describe "#wait of a server that was cut off the old primary" do
    describe "with the old primary blocked" do
      let(:unblock_cmd) { "grep -qxF #{"#{postgres_server.vm.private_ipv4} #{postgres_resource.private_hostname}".shellescape} /etc/hosts && sudo rm -f /etc/postgresql/18/main/conf.d/210-cut-off.conf && { sudo pkill -HUP -u postgres -f \\^/usr/lib/postgresql/18/bin/postgres\\  || true; } && sudo ip -4 route flush type unreachable" }

      before { nx.incr_old_primary_blocked }

      it "keeps the block while a failover is under way" do
        create_standby(label: "taking_over")
        expect { nx.wait }.to nap(5)
      end

      it "removes the block once the server follows the current primary" do
        expect(sshable).to receive(:_cmd).with(unblock_cmd, timeout: 10).and_return("")
        expect { nx.wait }.to nap(6 * 60 * 60)
        expect(server.old_primary_blocked_set?(cached: false)).to be false
      end

      it "makes a standby that still follows a server whose take over was called off reconnect to the primary" do
        ["", "standby\n"].each do |streaming|
          standby_nx = create_standby_nexus
          standby_nx.incr_old_primary_blocked
          expect(standby_nx.resource.representative_server.vm.sshable).to receive(:_cmd).with(/psql/, stdin: /"state" = 'streaming'/).and_return(streaming)
          expect(standby_nx.vm.sshable).to receive(:_cmd).with(unblock_cmd, timeout: 10).and_return("")
          expect(standby_nx.vm.sshable).to receive(:_cmd).with("sudo pkill -TERM -f '^postgres: .*walreceiver' || true", timeout: 10).and_return("") if streaming.empty?
          expect { standby_nx.wait }.to nap(6 * 60 * 60)
          expect(standby_nx.postgres_server.old_primary_blocked_set?(cached: false)).to be false
        end
      end

      it "configures the server again if it does not follow the current primary" do
        expect(sshable).to receive(:_cmd).with(unblock_cmd, timeout: 10).and_raise(Sshable::SshError.new("grep", "", "", 1, nil))
        expect { nx.wait }.to nap(5)
        expect(server.configure_set?(cached: false)).to be true
        expect(server.old_primary_blocked_set?(cached: false)).to be true
      end

      it "retries if the server cannot be reached" do
        expect(sshable).to receive(:_cmd).with(unblock_cmd, timeout: 10).and_raise(Errno::ECONNREFUSED)
        expect { nx.wait }.to nap(5)
        expect(server.configure_set?(cached: false)).to be false
      end
    end
  end

  describe "#unavailable" do
    it "hops to lockout if lockout is set" do
      nx.incr_lockout
      expect { nx.unavailable }.to hop("lockout")
    end

    it "hops to wait if the server is available" do
      expect(nx).to receive(:available?).and_return(true)
      expect(nx).to receive(:decr_recycle_unavailable_server)
      expect { nx.unavailable }.to hop("wait")
    end

    it "resolves the page of a held failover only if the primary itself is back" do
      postgres_resource.page_failover_blocked("no standby is ready")
      page = Page.from_tag_parts("PGFailoverBlocked", postgres_resource.id)
      standby_nx = create_standby_nexus
      {standby_nx => false, nx => true}.each do |nexus, resolved|
        expect(nexus.vm.sshable).to receive(:_cmd).with(/psql/, stdin: "SELECT 1").and_return("1\n")
        expect { nexus.unavailable }.to hop("wait")
        expect(page.resolve_set?(cached: false)).to be resolved
      end
    end

    it "calls daemonized_restart if the server is not available" do
      expect(nx).to receive(:available?).and_return(false)
      expect(nx).to receive(:daemonized_restart)
      expect { nx.unavailable }.to nap(5)
      expect(postgres_server.recycle_unavailable_server_set?(cached: false)).to be true
    end

    it "calls daemonized_restart without incrementing recycle when recycle is already set" do
      postgres_server.incr_recycle_unavailable_server
      expect(nx).to receive(:available?).and_return(false)
      expect(nx).to receive(:daemonized_restart)
      expect { nx.unavailable }.to nap(5)
      expect(Strand.where(prog: "Postgres::ConvergePostgresResource", label: "start").count).to eq 0
    end

    it "does not create convergence strand if one is already running" do
      Strand.create(prog: "Postgres::ConvergePostgresResource", label: "start", parent_id: postgres_resource.strand.id)
      expect(nx).to receive(:available?).and_return(false)
      expect(nx).to receive(:daemonized_restart)
      expect { nx.unavailable }.to nap(5)
      expect(Strand.where(prog: "Postgres::ConvergePostgresResource", label: "start").count).to eq 1
      expect(postgres_server.recycle_unavailable_server_set?(cached: false)).to be true
    end

    it "keeps recycling the server when a dead host makes the restart raise" do
      expect(nx).to receive(:available?).and_return(false)
      expect(sshable).to receive(:d_check).with("postgres_restart").and_raise(Net::SSH::Disconnect)
      expect { nx.unavailable }.to nap(5)
      expect(postgres_server.recycle_unavailable_server_set?(cached: false)).to be true
    end

    it "waits for the lockout when a failover was triggered" do
      standby = create_postgres_server(resource: postgres_resource, timeline: postgres_timeline, is_representative: false)
      standby.strand.update(label: "wait")
      expect(server).to receive(:trigger_failover).with(mode: "unplanned").and_wrap_original do |_m, **|
        standby.incr_unplanned_take_over
        true
      end
      expect { nx.unavailable }.to nap(1)
      expect(Semaphore.where(strand_id: standby.id, name: "unplanned_take_over").count).to eq(1)
    end
  end

  describe "#fence" do
    it "runs checkpoints and perform lockout" do
      expect(nx).to receive(:decr_fence)
      expect(server).to receive(:_run_query).with("CHECKPOINT; CHECKPOINT; CHECKPOINT;", user: "postgres", dbname: "postgres")
      expect(sshable).to receive(:_cmd).with("sudo postgres/bin/lockout 18")
      expect(sshable).to receive(:_cmd).with("sudo systemctl stop postgres-metrics.timer")
      expect { nx.fence }.to hop("wait_fence_stop")
    end

    it "hops to lockout if lockout semaphore is set" do
      nx.incr_lockout
      expect { nx.fence }.to hop("lockout")
    end
  end

  def expect_autostart(mode)
    expect(sshable).to receive(:_cmd).with("echo #{mode} | sudo tee /etc/postgresql/18/main/start.conf > /dev/null && sudo sync /etc/postgresql/18/main/start.conf", timeout: 15).and_return("")
  end

  describe "#wait_fence_stop" do
    let(:stop_cmd) { "common/bin/daemonizer2 run stop_postgres sudo pg_ctlcluster 18 main stop -m fast" }

    def expect_stop_state(state)
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check stop_postgres").and_return(state)
    end

    it "starts the stop" do
      expect_stop_state("NotStarted")
      expect(sshable).to receive(:_cmd).with(stop_cmd, {log: true, stdin: nil})
      expect { nx.wait_fence_stop }.to nap(5)
    end

    it "waits while the stop runs" do
      expect_stop_state("InProgress")
      expect { nx.wait_fence_stop }.to nap(5)
    end

    it "hops to wait_in_fence once stopped" do
      expect_autostart("disabled")
      expect_stop_state("Succeeded")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean stop_postgres")
      expect { nx.wait_fence_stop }.to hop("wait_in_fence")
    end

    it "hops to wait_in_fence when autostart was turned off by an earlier run" do
      expect_autostart("disabled")
      expect_stop_state("Failed")
      expect(sshable).to receive(:_cmd).with("sudo pg_ctlcluster 18 main status").and_raise(Sshable::SshError.new("status", "", "Error: Cluster is disabled", 1, nil))
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean stop_postgres")
      expect { nx.wait_fence_stop }.to hop("wait_in_fence")
    end

    it "hops to wait_in_fence when pg_ctl gave up but postgres has stopped" do
      expect_autostart("disabled")
      expect_stop_state("Failed")
      expect(sshable).to receive(:_cmd).with("sudo pg_ctlcluster 18 main status").and_raise(Sshable::SshError.new("status", "", "", 3, nil))
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean stop_postgres")
      expect { nx.wait_fence_stop }.to hop("wait_in_fence")
    end

    it "clears the failed stop to run it again when postgres still runs" do
      expect_stop_state("Failed")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean stop_postgres")
      expect(sshable).to receive(:_cmd).with("sudo pg_ctlcluster 18 main status").and_return("pg_ctl: server is running")
      expect { nx.wait_fence_stop }.to nap(5)
    end

    it "raises when the status check fails otherwise" do
      expect_stop_state("Failed")
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean stop_postgres")
      expect(sshable).to receive(:_cmd).with("sudo pg_ctlcluster 18 main status").and_raise(Sshable::SshError.new("status", "", "", 4, nil))
      expect { nx.wait_fence_stop }.to raise_error(Sshable::SshError)
    end

    it "hops to lockout if lockout semaphore is set" do
      nx.incr_lockout
      expect { nx.wait_fence_stop }.to hop("lockout")
    end
  end

  describe "#wait_in_fence" do
    it "naps if unfence is not set" do
      expect { nx.wait_in_fence }.to nap(60)
    end

    it "hops to wait if unfence is set" do
      expect_autostart("auto")
      nx.incr_unfence
      expect { nx.wait_in_fence }.to hop("wait")
      expect(Semaphore.where(strand_id: server.id, name: "unfence").count).to eq(0)
      expect(Semaphore.where(strand_id: server.id, name: "configure").count).to eq(1)
      expect(Semaphore.where(strand_id: server.id, name: "restart").count).to eq(1)
    end
  end

  describe "#prepare_for_unplanned_take_over" do
    let(:standby_nx) { @standby_nx }

    before do
      server
      @standby_nx = create_standby_nexus
    end

    it "increments lockout for primary and hops to wait_representative_lockout" do
      standby_nx.incr_unplanned_take_over
      expect { standby_nx.prepare_for_unplanned_take_over }.to hop("wait_representative_lockout")
      expect(Semaphore.where(strand_id: postgres_server.id, name: "lockout").count).to eq(1)
      expect(Semaphore.where(strand_id: standby_nx.postgres_server.id, name: "unplanned_take_over").count).to eq(0)
      expect(standby_nx.take_over_mode).to eq("unplanned")
    end

    it "does not lock the primary out again if that was done already" do
      postgres_server.strand.update(label: "wait_locked_out")
      expect { standby_nx.prepare_for_unplanned_take_over }.to hop("wait_representative_lockout")
      expect(postgres_server.lockout_set?).to be false
    end
  end

  describe "#wait_representative_lockout" do
    let(:standby_nx) { @standby_nx }

    before do
      server
      @standby_nx = create_standby_nexus
    end

    it "hops to verify_take_over when representative server is in wait_locked_out state" do
      postgres_server.strand.update(label: "wait_locked_out")
      expect { standby_nx.wait_representative_lockout }.to hop("verify_take_over")
    end

    it "goes back to being a standby once the lockout was called off, but not before it has begun" do
      standby_nx.take_over_mode = "unplanned"
      standby_nx.incr_hold_lockout
      postgres_server.strand.update(label: "unavailable")
      postgres_server.incr_lockout
      expect { standby_nx.wait_representative_lockout }.to nap(1)

      postgres_server.decr_lockout
      postgres_server.strand.update(label: "wait")
      expect { standby_nx.wait_representative_lockout }.to hop("wait")
      expect([standby_nx.take_over_mode, standby_nx.hold_lockout_set?]).to eq([nil, false])
    end

    describe "with synchronous replication" do
      let(:sibling) { create_standby }
      let(:standby_nx) { @fresh_nx ||= described_class.new(Strand[@standby_nx.strand.id]) }

      before do
        enable_sync_replication
        postgres_server.update(synchronous_standby_ids: Sequel.pg_array([@standby_nx.postgres_server.id, sibling.id], :uuid))
        postgres_server.strand.update(label: "wait_locked_out", stack: [{}])
      end

      def expect_cut_off
        expect(standby_nx.resource.servers.find { it.id == sibling.id }.vm.sshable).to receive(:_cmd).with(
          "echo #{"restore_command = ''".shellescape} | sudo tee /etc/postgresql/18/main/conf.d/210-cut-off.conf > /dev/null && " \
          "{ sudo pkill -HUP -u postgres -f \\^/usr/lib/postgresql/18/bin/postgres\\  || true; } && " \
          "sudo ip route replace unreachable #{postgres_server.vm.private_ipv4_string} && " \
          "sudo sed -i #{"s/^.* #{Regexp.escape(postgres_resource.private_hostname)}$/#{standby_nx.vm.private_ipv4} #{postgres_resource.private_hostname}/".shellescape} /etc/hosts && " \
          "sudo sync /etc/hosts && { sudo pkill -TERM -f '^postgres: .*walreceiver' || true; }", timeout: 10,
        )
      end

      it "cuts the other standbys off a primary that could not be fenced, before the promotion" do
        expect_cut_off.and_return("")
        expect { standby_nx.wait_representative_lockout }.to hop("verify_take_over")
        expect(sibling.old_primary_blocked_set?(cached: false)).to be true
      end

      it "marks a standby only once that is still cut off from an earlier primary" do
        sibling.incr_old_primary_blocked
        expect_cut_off.and_return("")
        expect { standby_nx.wait_representative_lockout }.to hop("verify_take_over")
        expect(Semaphore.where(strand_id: sibling.id, name: "old_primary_blocked").count).to eq(1)
      end

      it "goes on if a standby cannot be cut off" do
        expect_cut_off.and_raise(Errno::ECONNREFUSED)
        expect { standby_nx.wait_representative_lockout }.to hop("verify_take_over")
      end

      it "leaves a standby alone that could not acknowledge commits, and every standby if the primary is fenced" do
        [[nil, {}], [Sequel.pg_array([sibling.id], :uuid), {"lockout_succeeded" => true}]].each do |ids, frame|
          postgres_server.update(synchronous_standby_ids: ids)
          postgres_server.strand.update(stack: [frame])
          nexus = described_class.new(Strand[@standby_nx.strand.id])
          expect(nexus.resource.servers.find { it.id == sibling.id }.vm.sshable).not_to receive(:_cmd)
          expect { nexus.wait_representative_lockout }.to hop("verify_take_over")
        end
      end
    end

    it "naps when representative server is not in wait_locked_out state" do
      postgres_server.strand.update(label: "wait_lockout_attempt")
      expect { standby_nx.wait_representative_lockout }.to nap(1)
    end
  end

  describe "#verify_take_over" do
    let(:standby) { create_standby(label: "verify_take_over") }
    let(:sibling) { create_standby }
    let(:standby_nx) { described_class.new(standby.strand) }
    let(:blocked_page) { Page.from_tag_parts("PGFailoverBlocked", postgres_resource.id) }

    before do
      postgres_server.strand.update(label: "wait_locked_out", stack: [{"lockout_succeeded" => true}])
      standby
    end

    def expect_lsn(server, lsn)
      sshable = standby_nx.resource.servers.find { it.id == server.id }.vm.sshable
      sshable = standby_nx.postgres_server.vm.sshable if server.id == standby.id
      expectation = expect(sshable).to receive(:_cmd).with(/psql/, stdin: /pg_last_wal_receive_lsn/, timeout: 5)
      lsn ? expectation.and_return("t,#{lsn},#{lsn},00000001\n") : expectation.and_raise(Errno::ECONNREFUSED)
    end

    it "takes over at once if there is no other standby" do
      expect(standby_nx.postgres_server.vm.sshable).not_to receive(:_cmd)
      expect { standby_nx.verify_take_over }.to hop("prepare_taking_over")
    end

    it "starts over if the server that it is to replace is not the primary any more" do
      postgres_server.strand.update(label: "wait")
      expect { standby_nx.verify_take_over }.to hop("wait_representative_lockout")
    end

    describe "with async replication" do
      before { postgres_resource.update(ha_type: PostgresResource::HaType::ASYNC) }

      it "hands over to a standby that got further before the primary was fenced" do
        sibling
        expect_lsn(standby, "1/5")
        expect_lsn(sibling, "1/6")
        expect { standby_nx.verify_take_over }.to hop("wait")
        expect(sibling.unplanned_take_over_set?).to be true
      end

      it "takes over if the other standby is not ahead, is not known, or cannot take over" do
        sibling
        create_standby(label: "unavailable")
        ["1/5", nil].each do |lsn|
          expect_lsn(standby, "1/5")
          expect_lsn(sibling, lsn)
          expect { standby_nx.verify_take_over }.to hop("prepare_taking_over")
        end
      end

      it "takes over if no position can be read" do
        sibling
        expect_lsn(standby, nil)
        expect_lsn(sibling, nil)
        expect { standby_nx.verify_take_over }.to hop("prepare_taking_over")
      end
    end

    describe "with sync replication" do
      let(:old_primary) { standby_nx.resource.representative_server }

      before do
        enable_sync_replication
        postgres_server.update(synchronous_standby_ids: Sequel.pg_array([standby.id, sibling.id], :uuid))
      end

      it "takes over if it has everything that the other synchronous standby has, and keeps the positions" do
        expect_lsn(sibling, "1/5")
        expect_lsn(standby, "1/5")
        expect { standby_nx.verify_take_over }.to hop("prepare_taking_over")
        expect(old_primary.fenced_standby_lsns).to eq({standby.id => "00000001/1/5", sibling.id => "00000001/1/5"})
      end

      it "goes by positions that may still change only while they are read if the primary could not be fenced" do
        postgres_server.strand.update(stack: [{}])
        expect_lsn(sibling, "1/5")
        expect_lsn(standby, "1/5")
        expect { standby_nx.verify_take_over }.to hop("prepare_taking_over")
        expect(old_primary.fenced_standby_lsns).to be_nil
      end

      it "goes back to being a standby after a minute, so that another way can be found" do
        refresh_frame(standby_nx, new_values: {"take_over_blocked_since" => Time.now.to_i - 61})
        expect_lsn(sibling, nil)
        expect_lsn(standby, "1/5")
        expect { standby_nx.verify_take_over }.to hop("wait")
        expect(standby_nx.take_over_blocked_since).to be_nil
      end

      it "holds while the position of a synchronous standby is not known" do
        expect_lsn(sibling, nil)
        expect_lsn(standby, "1/5")
        expect { standby_nx.verify_take_over }.to nap(2)
        expect(blocked_page.summary).to include("cannot read the position of #{sibling.ubid}", "set force_take_over on #{standby.ubid}")

        standby_nx.incr_force_take_over
        expect { standby_nx.verify_take_over }.to hop("prepare_taking_over")
        expect(standby_nx.force_take_over_set?).to be false
        expect(blocked_page.resolve_set?).to be true
      end

      it "remembers the final position of a standby that is lost later" do
        old_primary.update(fenced_standby_lsns: Sequel.pg_jsonb_wrap({sibling.id => "00000001/1/4"}))
        expect_lsn(sibling, nil)
        expect_lsn(standby, "1/5")
        expect { standby_nx.verify_take_over }.to hop("prepare_taking_over")
        expect(old_primary.fenced_standby_lsns).to eq({sibling.id => "00000001/1/4", standby.id => "00000001/1/5"})
      end

      it "takes over without proof if the primary never had a synchronous standby" do
        old_primary.update(synchronous_standby_ids: nil)
        expect_lsn(sibling, nil)
        expect_lsn(standby, "1/5")
        expect { standby_nx.verify_take_over }.to hop("prepare_taking_over")
        expect(blocked_page).to be_nil
      end

      it "hands over to a standby that is ahead" do
        expect_lsn(sibling, "1/6")
        expect_lsn(standby, "1/5")
        expect { standby_nx.verify_take_over }.to hop("wait")
        expect(sibling.unplanned_take_over_set?).to be true
      end

      it "waits for a standby that is ahead, but cannot take over now" do
        sibling.strand.update(label: "configure")
        expect_lsn(sibling, "1/6")
        expect_lsn(standby, "1/5")
        expect { standby_nx.verify_take_over }.to nap(2)
        expect(blocked_page.summary).to include("#{sibling.ubid} is ahead of #{standby.ubid}")
      end
    end

    it "does not take over next to another standby that already does, not even if it is forced" do
      rival = create_standby(label: "taking_over")
      expect { standby_nx.verify_take_over }.to hop("wait")

      standby_nx.incr_force_take_over
      expect { standby_nx.wait_representative_lockout }.to nap(1)
      expect(blocked_page.summary).to include("#{standby.ubid} is forced to take over, but has to wait for #{rival.ubid}")

      rival.strand.update(label: "wait")
      expect { standby_nx.wait_representative_lockout }.to hop("prepare_taking_over")
    end

    it "notices another take over that starts while the positions are read" do
      rival = create_standby
      expect_lsn(standby, "1/5")
      expect_lsn(rival, "1/5")
      expect(standby_nx.resource).to receive(:lock!).and_wrap_original { |m|
        rival.strand.update(label: "taking_over")
        m.call
      }.twice
      expect { standby_nx.verify_take_over }.to hop("wait")
    end

    it "starts over if the primary returns to service at the last moment" do
      standby_nx.incr_force_take_over
      expect(standby_nx.resource).to receive(:lock!).and_wrap_original do |m|
        postgres_server.strand.this.update(label: "wait")
        m.call
      end
      expect { standby_nx.verify_take_over }.to hop("wait_representative_lockout")
    end

    it "does not replace a primary that has taken over meanwhile" do
      standby_nx.incr_force_take_over
      rival = create_standby
      standby_nx.resource.representative_server
      postgres_server.this.update(is_representative: false)
      rival.this.update(is_representative: true)
      expect { standby_nx.verify_take_over }.to hop("wait")
    end
  end

  describe "#lockout" do
    it "buds lockout child programs and hops to wait_lockout_attempt" do
      expect(nx).to receive(:bud).with(Prog::Postgres::PostgresLockout, {"mechanism" => "pg_stop", "abandonable" => nil})
      expect(nx).to receive(:bud).with(Prog::Postgres::PostgresLockout, {"mechanism" => "hba", "abandonable" => nil})
      expect(nx).to receive(:bud).with(Prog::Postgres::PostgresLockout, {"mechanism" => "host_routing", "abandonable" => nil})
      expect { nx.lockout }.to hop("wait_lockout_attempt")
      expect(Semaphore.where(strand_id: server.id, name: "lockout").count).to eq(0)
    end

    it "skips host_routing lockout on cloud providers" do
      gcp_location = Location.create(
        name: "us-central1", display_name: "gcp-us-central1", ui_name: "gcp-us-central1",
        visible: true, provider: "gcp", project:,
      )
      LocationCredentialGcp.create_with_id(gcp_location,
        project_id: "test-project",
        service_account_email: "test@test-project.iam.gserviceaccount.com",
        credentials_json: "{}")
      server.resource.update(location_id: gcp_location.id)

      expect { nx.lockout }.to hop("wait_lockout_attempt")
      child_mechanisms = Strand.where(parent_id: st.id, prog: "Postgres::PostgresLockout").map { it.stack.first["mechanism"] }
      expect(child_mechanisms).to contain_exactly("pg_stop", "hba")
    end

    it "dispatches detach_nic on AWS" do
      aws_location = Location.create(
        name: "us-west-2", display_name: "aws-us-west-2", ui_name: "aws-us-west-2",
        visible: true, provider: "aws", project:,
      )
      LocationCredentialAws.create_with_id(aws_location, access_key: "k", secret_key: "s")
      server.resource.update(location_id: aws_location.id)

      expect { nx.lockout }.to hop("wait_lockout_attempt")
      child_mechanisms = Strand.where(parent_id: st.id, prog: "Postgres::PostgresLockout").map { it.stack.first["mechanism"] }
      expect(child_mechanisms).to contain_exactly("pg_stop", "hba", "detach_nic")
    end
  end

  describe "#wait_lockout_attempt" do
    it "hops to wait_locked_out when lockout succeeds" do
      nx.strand.update(label: "wait_lockout_attempt", stack: [{"lockout_succeeded" => true}])
      expect { nx.wait_lockout_attempt }.to hop("wait_locked_out")
    end

    it "naps when children are still running" do
      Strand.create(parent_id: st.id, prog: "Postgres::PostgresLockout", label: "start", stack: [{"mechanism" => "pg_stop"}])
      expect { nx.wait_lockout_attempt }.to nap(0.5)
    end

    def add_lockout_child(mechanism, outcome = nil)
      child = Strand.create(parent_id: st.id, prog: "Postgres::PostgresLockout", label: "start", stack: [{"subject_id" => server.id, "mechanism" => mechanism}])
      child.update(exitval: Sequel.pg_jsonb_wrap({"mechanism" => mechanism, "outcome" => outcome})) if outcome
      child
    end

    it "hops to wait_locked_out as soon as one mechanism fenced the server, without waiting for the others" do
      add_lockout_child("host_routing")
      child = add_lockout_child("pg_stop")
      child_nx = Prog::Postgres::PostgresLockout.new(child)
      expect(child_nx.postgres_server.vm.sshable).to receive(:_cmd).with(/echo disabled/, timeout: 15).and_return("")
      expect(child_nx.postgres_server.vm.sshable).to receive(:_cmd).with("timeout 10 sudo pg_ctlcluster 18 main stop -m immediate", timeout: 15).and_return("")
      expect { child_nx.start }.to exit({"mechanism" => "pg_stop", "outcome" => "fenced"})
      child.update(exitval: Sequel.pg_jsonb_wrap({"mechanism" => "pg_stop", "outcome" => "fenced"}))
      expect { nx.wait_lockout_attempt }.to hop("wait_locked_out")
      expect(nx.fenced_by).to eq("pg_stop")
      expect(Strand.where(parent_id: st.id).select_map(:exitval)).to eq([nil])
    end

    it "does not take the hba mechanism alone as a fence" do
      add_lockout_child("host_routing")
      add_lockout_child("hba", "fenced")
      expect { nx.wait_lockout_attempt }.to nap(0.5)
    end

    it "hops to wait_locked_out when all children complete without success" do
      Strand.create(parent_id: st.id, prog: "Postgres::Restart", label: "start", stack: [{}])
      add_lockout_child("pg_stop", "failed")
      add_lockout_child("hba", "failed")
      expect { nx.wait_lockout_attempt }.to hop("wait_locked_out")
    end

    it "calls the lockout off if the primary answers, but only once no mechanism can fence it any more" do
      nx.incr_lockout
      nx.incr_fence
      nx.incr_recycle_unavailable_server
      nx.lockout_abandonable = true
      running = add_lockout_child("host_routing")
      add_lockout_child("pg_stop", "available")
      expect { nx.wait_lockout_attempt }.to nap(0.5)

      running.update(exitval: Sequel.pg_jsonb_wrap({"mechanism" => "host_routing", "outcome" => "failed"}))
      expect_autostart("auto")
      expect { nx.wait_lockout_attempt }.to hop("wait")
      expect([nx.lockout_set?, nx.fence_set?, nx.found_available, nx.lockout_abandonable]).to eq([false, false, nil, nil])
      expect(server.configure_set?(cached: false)).to be true
      expect(server.needs_recycling?).to be false
    end

    it "keeps positions that do not change when the lockout is called off, because the server is not coming back" do
      deleted, following = create_standby, create_standby
      deleted.incr_destroy
      gone_id = PostgresServer.generate_uuid
      server.update(fenced_standby_lsns: Sequel.pg_jsonb_wrap({deleted.id => "00000001/1/2", gone_id => "00000001/1/3", following.id => "00000001/1/5"}))
      expect_autostart("auto")
      expect { nx.call_off_lockout }.to hop("wait")
      expect(server.fenced_standby_lsns).to eq({deleted.id => "00000001/1/2", gone_id => "00000001/1/3"})
    end

    it "locks the primary out again if it cannot be reached any more to call the lockout off" do
      refresh_frame(nx, new_frame: {"found_available" => true, "lockout_abandonable" => true})
      expect(sshable).to receive(:_cmd).and_raise(Errno::ECONNREFUSED)
      expect { nx.call_off_lockout }.to hop("lockout")
      expect([nx.found_available, nx.lockout_abandonable]).to eq([nil, true])
    end

    it "keeps a primary fenced that answered one mechanism if another one has succeeded" do
      add_lockout_child("pg_stop", "available")
      add_lockout_child("host_routing", "fenced")
      expect { nx.wait_lockout_attempt }.to hop("wait_locked_out")
    end
  end

  describe "#wait_locked_out" do
    let(:standby) { create_standby }
    let(:blocked_page) { Page.from_tag_parts("PGFailoverBlocked", postgres_resource.id) }
    let(:autostart_cmd) { "echo auto | sudo tee /etc/postgresql/18/main/start.conf > /dev/null && sudo sync /etc/postgresql/18/main/start.conf" }

    before { st.update(label: "wait_locked_out", stack: [{"locked_out" => true, "lockout_succeeded" => true, "fenced_by" => "pg_stop"}]) }

    it "naps for 24 hours once it is replaced" do
      server.update(is_representative: false)
      expect { nx.wait_locked_out }.to nap(24 * 60 * 60)
    end

    it "leaves a take over that is in progress alone" do
      standby.strand.update(label: "taking_over")
      nx.incr_lockout
      expect(sshable).not_to receive(:_cmd)
      expect { nx.wait_locked_out }.to nap(10)
      expect(nx.lockout_set?).to be false
    end

    it "starts another take over if the last one ended without a new primary" do
      standby
      server.lsn_monitor_ds.insert(postgres_server_id: server.id, last_known_lsn: "1/5", observed_at: Time.now)
      postgres_resource.update(ha_type: PostgresResource::HaType::ASYNC)
      nx.resource.reload
      expect(nx.resource.servers.find { it.id == standby.id }.vm.sshable).to receive(:_cmd).with(/psql/, stdin: /pg_last_wal_receive_lsn/, timeout: 5).and_return("t,1/5,1/5,00000001\n")
      expect { nx.wait_locked_out }.to nap(10)
      expect(standby.unplanned_take_over_set?).to be true
    end

    it "goes back to service if no standby can take over" do
      expect(sshable).to receive(:_cmd).with("true").and_return("")
      expect(sshable).to receive(:_cmd).with(autostart_cmd, timeout: 15).and_return("")
      expect { nx.wait_locked_out }.to hop("wait")
      expect([nx.locked_out, nx.lockout_succeeded, nx.fenced_by]).to all(be_nil)
      expect(server.restart_set?(cached: false)).to be true
      expect(server.configure_set?(cached: false)).to be true
    end

    it "restores the network of a VM on a metal host first" do
      server.vm.update(vm_host_id: create_vm_host(location_id:).id)
      server.vm.incr_keep_link_down
      add_ipv4_to_vm(server.vm, "128.0.0.1")
      expect(server.vm.vm_host.sshable).to receive(:_cmd).with(/systemctl show/, timeout: 5).and_return("active\n")
      expect_host_link_restored(server.vm)
      expect(sshable).to receive(:_cmd).with(autostart_cmd, timeout: 15).and_return("")
      expect { nx.wait_locked_out }.to hop("wait")
      expect(server.vm.keep_link_down_set?(cached: false)).to be false
    end

    it "restores only the IPv6 route of a VM without a public IPv4 address" do
      server.vm.update(vm_host_id: create_vm_host(location_id:).id)
      server.vm.assigned_vm_address.destroy
      server.vm.reload
      expect_host_link_restored(server.vm)
      server.restore_host_link
    end

    it "stays locked out and pages if its network interface was removed, also by an attempt that ended late" do
      %w[detach_nic delete_nic].each do |mechanism|
        st.update(stack: [{"locked_out" => true, "lockout_succeeded" => true, "fenced_by" => "pg_stop"}])
        Strand.create(parent_id: st.id, prog: "Postgres::PostgresLockout", label: "start", stack: [{"mechanism" => mechanism}], exitval: {"mechanism" => mechanism, "outcome" => "fenced"})
        expect(sshable).not_to receive(:_cmd)
        locked_out = described_class.new(st)
        expect { locked_out.wait_locked_out }.to nap(10)
        expect(locked_out.interface_removed).to be true
        expect(blocked_page.summary).to include("#{server.ubid} is locked out, and no standby can take over")
      end
    end

    it "goes back to service if the attempt to remove its network interface failed" do
      Strand.create(parent_id: st.id, prog: "Postgres::PostgresLockout", label: "start", stack: [{"mechanism" => "detach_nic"}], exitval: {"mechanism" => "detach_nic", "outcome" => "failed"})
      expect(sshable).to receive(:_cmd).with("true").and_return("")
      expect(sshable).to receive(:_cmd).with(autostart_cmd, timeout: 15).and_return("")
      expect { nx.wait_locked_out }.to hop("wait")
    end

    it "pages if it cannot be brought back either" do
      expect(sshable).to receive(:_cmd).with("true").and_raise(Errno::ECONNREFUSED)
      expect { nx.wait_locked_out }.to nap(10)
      expect(blocked_page.summary).to include("#{server.ubid} is locked out, and no standby can take over")
    end

    it "is brought back only by an operator if a standby may have acknowledged commits in its place" do
      server.update(synchronization_status: "catching_up")
      expect { nx.wait_locked_out }.to nap(10)

      nx.incr_force_take_over
      expect(sshable).to receive(:_cmd).with(autostart_cmd, timeout: 15).and_return("")
      expect { nx.wait_locked_out }.to hop("wait")
      expect(server.reload.synchronization_status).to eq("ready")
      expect(nx.force_take_over_set?).to be false
    end

    it "waits until no lockout attempt can fence it again" do
      Strand.create(parent_id: st.id, prog: "Postgres::PostgresLockout", label: "start", stack: [{"mechanism" => "pg_stop"}])
      nx.incr_force_take_over
      expect(sshable).not_to receive(:_cmd)
      expect { nx.wait_locked_out }.to nap(1)
    end

    it "is locked out again if it cannot be brought back" do
      nx.incr_force_take_over
      expect(sshable).to receive(:_cmd).and_raise(Errno::ECONNREFUSED)
      expect { nx.wait_locked_out }.to hop("lockout")
      expect([nx.lockout_succeeded, nx.fenced_by, nx.lockout_abandonable]).to eq([nil, nil, true])
    end

    it "is locked out again if a standby has started to take over meanwhile" do
      nx.incr_force_take_over
      expect(sshable).to receive(:_cmd) do
        standby.strand.update(label: "taking_over")
        ""
      end
      expect { nx.wait_locked_out }.to hop("lockout")
      expect(nx.lockout_abandonable).to be_nil
    end
  end

  describe "a standby that cannot be promoted" do
    let(:standby) { create_standby(label: "taking_over") }
    let(:standby_nx) { described_class.new(standby.strand) }
    let(:standby_sshable) { standby_nx.postgres_server.vm.sshable }
    let(:old_primary) { standby_nx.resource.representative_server }
    let(:blocked_page) { Page.from_tag_parts("PGFailoverBlocked", postgres_resource.id) }

    before do
      postgres_server.strand.update(label: "wait_locked_out", stack: [{"locked_out" => true, "lockout_succeeded" => true}])
      refresh_frame(standby_nx, new_values: {"promote_failing_since" => Time.now.to_i - 61, "promote_requested" => true})
      postgres_server.update(synchronization_status: "catching_up")
    end

    def expect_check(state)
      expectation = expect(standby_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check promote_postgres")
      state ? expectation.and_return(state) : expectation.and_raise(Errno::ECONNREFUSED)
    end

    def expect_stopped(control_state)
      expect(standby_sshable).to receive(:_cmd).with(/psql/, stdin: "SELECT 1", timeout: 3).and_raise(Sshable::SshError.new("", "", "", 2, nil))
      expect(standby_sshable).to receive(:_cmd).with(/systemctl show/, timeout: 15).and_return("inactive\n").at_least(:once)
      expect(standby_sshable).to receive(:_cmd).with(/pg_controldata/, timeout: 15).and_return("Database cluster state:               #{control_state}\n")
    end

    def expect_promote
      expect(standby_sshable).to receive(:_cmd).with("common/bin/daemonizer2 run promote_postgres sudo postgres/bin/promote 18", {log: true, stdin: nil})
    end

    it "keeps trying for a minute" do
      refresh_frame(standby_nx, new_frame: {"promote_requested" => true})
      expect_check(nil)
      expect { standby_nx.taking_over }.to nap(2)
      expect(standby_nx.promote_failing_since).to be_within(5).of(Time.now.to_i)
    end

    it "keeps trying while Postgres is still replaying WAL" do
      expect_check("Failed")
      expect(standby_sshable).to receive(:_cmd).with(/psql/, stdin: "SELECT 1", timeout: 3).and_return("1\n")
      expect_promote
      expect { standby_nx.taking_over }.to nap(2)
    end

    it "is given up if it was lost before its promotion was requested, as the old primary can go on" do
      postgres_server.update(synchronization_status: "ready")
      refresh_frame(standby_nx, new_values: {"promote_requested" => nil})
      expect_check(nil)
      expect(old_primary.vm.sshable).to receive(:_cmd).with("true").and_return("")
      expect { standby_nx.taking_over }.to hop("lockout")
      expect(standby_nx.take_over_failed).to be true
    end

    it "is given up if it is down and its control file proves that it was never promoted" do
      expect_check("Failed")
      expect_stopped("in archive recovery")
      expect(old_primary.vm.sshable).to receive(:_cmd).with("true").and_return("")
      expect { standby_nx.taking_over }.to hop("lockout")
      expect(postgres_server.reload.synchronization_status).to eq("ready")
    end

    it "is started again if it was promoted, but is down, and there is no other server to use" do
      expect_check("Failed")
      expect_stopped("in production")
      expect(standby_sshable).to receive(:_cmd).with("common/bin/daemonizer2 check postgres_restart").and_return("NotStarted")
      expect(standby_sshable).to receive(:_cmd).with(/run postgres_restart/, {log: true, stdin: nil})
      expect_promote
      expect { standby_nx.taking_over }.to nap(2)
      expect(blocked_page.summary).to include("#{standby.ubid} cannot be promoted", "set force_take_over on #{postgres_server.ubid} to go back to it")
    end

    it "pages without the advice to go back if it was never promoted, and does not restart a server that is not down" do
      postgres_server.update(synchronization_status: "ready")
      refresh_frame(standby_nx, new_values: {"promote_requested" => nil})
      expect_check("Failed")
      expect(standby_sshable).to receive(:_cmd).with(/psql/, stdin: "SELECT 1", timeout: 3).and_raise(Sshable::SshError.new("", "", "", 2, nil))
      expect(standby_sshable).to receive(:_cmd).with(/systemctl show/, timeout: 15).and_return("active\n")
      expect(old_primary.vm.sshable).to receive(:_cmd).with("true").and_raise(Errno::ECONNREFUSED)
      expect { standby_nx.taking_over }.to nap(0)
      expect(blocked_page.summary).to end_with("there is no other server to use")
    end

    it "makes room for a sibling that has every commit the old primary acknowledged" do
      enable_sync_replication
      sibling = create_standby
      lsns = {standby.id => "00000001/1/5", sibling.id => "00000001/1/5"}
      postgres_server.update(synchronous_standby_ids: Sequel.pg_array(lsns.keys, :uuid), fenced_standby_lsns: Sequel.pg_jsonb_wrap(lsns))
      expect_check(nil)
      expect(standby_nx.resource.servers.find { it.id == standby.id }.vm.sshable).to receive(:_cmd).with(/psql/, stdin: /pg_last_wal_receive_lsn/, timeout: 5).and_raise(Errno::ECONNREFUSED)
      expect(standby_nx.resource.servers.find { it.id == sibling.id }.vm.sshable).to receive(:_cmd).with(/psql/, stdin: /pg_last_wal_receive_lsn/, timeout: 5).and_return("t,1/5,1/5,00000001\n")
      expect { standby_nx.taking_over }.to hop("lockout")
    end

    it "is never given up during a major version upgrade" do
      postgres_server.update(version: "17")
      expect_check(nil)
      expect { standby_nx.taking_over }.to nap(2)
      expect(blocked_page).to be_nil
    end

    it "is given up at its next failure if an operator forces another server, which waits for the lockout" do
      refresh_frame(standby_nx, new_frame: {"promote_requested" => true})
      sibling_nx = described_class.new(create_standby(label: "wait_representative_lockout").strand)
      sibling_nx.incr_force_take_over
      expect_check(nil)
      expect { standby_nx.taking_over }.to hop("lockout")

      standby.strand.update(label: "wait_lockout_attempt")
      expect { sibling_nx.wait_representative_lockout }.to nap(1)
      expect(blocked_page.summary).to include("has to wait for #{standby.ubid}")
      standby.strand.update(label: "wait_locked_out")
      expect { sibling_nx.wait_representative_lockout }.to hop("prepare_taking_over")
    end

    it "is given up at its next failure if an operator forces the old primary" do
      refresh_frame(standby_nx, new_frame: {"promote_requested" => true})
      postgres_server.incr_force_take_over
      expect_check(nil)
      expect { standby_nx.taking_over }.to hop("lockout")
    end

    it "hands a planned failover to the lockout of the old primary, which looks for another way" do
      postgres_server.strand.update(label: "wait_in_fence", stack: [{}])
      postgres_server.incr_force_take_over
      expect_check(nil)
      expect { standby_nx.taking_over }.to hop("lockout")
      expect { nx.wait_in_fence }.to hop("wait_locked_out")
      expect([nx.locked_out, nx.lockout_succeeded, nx.fenced_by]).to eq([true, true, "pg_stop"])
    end

    it "is given up as well if it cannot be prepared for its promotion" do
      postgres_server.update(synchronization_status: "ready")
      refresh_frame(standby_nx, new_values: {"promote_requested" => nil})
      standby_nx.incr_hold_lockout
      expect(standby_sshable).to receive(:_cmd).with("sudo postgres/bin/lockout 18").and_raise(Errno::ECONNREFUSED)
      expect(standby_sshable).to receive(:_cmd).with(/psql/, stdin: "SELECT 1", timeout: 3).and_raise(Errno::ECONNREFUSED)
      expect(old_primary.vm.sshable).to receive(:_cmd).with("true").and_return("")
      expect { standby_nx.prepare_taking_over }.to hop("lockout")
    end

    it "waits to be recycled after its lockout" do
      refresh_frame(standby_nx, new_values: {"take_over_failed" => true})
      standby_nx.incr_hold_lockout
      standby.update(synchronization_status: "ready")
      expect { standby_nx.wait_locked_out }.to nap(24 * 60 * 60)
      expect(standby.reload.synchronization_status).to eq("catching_up")
      expect(standby.recycle_unavailable_server_set?).to be true
      expect([standby_nx.take_over_failed, standby_nx.promote_requested, standby_nx.promote_failing_since]).to all(be_nil)
      expect(standby_nx.hold_lockout_set?).to be false
    end
  end

  describe "#prepare_for_planned_take_over" do
    before do
      @standby_nx = create_standby_nexus
    end

    it "starts fencing on representative server" do
      @standby_nx.incr_planned_take_over
      expect { @standby_nx.prepare_for_planned_take_over }.to hop("wait_fencing_of_old_primary")
      expect(Semaphore.where(strand_id: @standby_nx.postgres_server.id, name: "planned_take_over").count).to eq(0)
      expect(Semaphore.where(strand_id: postgres_server.id, name: "fence").count).to eq(1)
      expect(@standby_nx.take_over_mode).to eq("planned")
    end
  end

  describe "#wait_fencing_of_old_primary" do
    before do
      @standby_nx = create_standby_nexus
    end

    it "hops to verify_planned_take_over when representative server is in wait_in_fence state" do
      postgres_server.strand.update(label: "wait_in_fence")
      expect { @standby_nx.wait_fencing_of_old_primary }.to hop("verify_planned_take_over")
    end

    it "naps when representative server is not in wait_in_fence state" do
      postgres_server.strand.update(label: "fence")
      expect { @standby_nx.wait_fencing_of_old_primary }.to nap(1)
    end
  end

  describe "#promote_read_replica" do
    it "runs promote command if not started yet" do
      expect(sshable).to receive(:d_check).with("promote_postgres").and_return("NotStarted")
      expect(sshable).to receive(:d_run).with("promote_postgres", "sudo", "postgres/bin/promote", "18")
      expect { nx.promote_read_replica }.to nap(5)
    end

    it "retries promote command if previous run failed" do
      expect(sshable).to receive(:d_check).with("promote_postgres").and_return("Failed")
      expect(sshable).to receive(:d_run).with("promote_postgres", "sudo", "postgres/bin/promote", "18")
      expect { nx.promote_read_replica }.to nap(5)
    end

    it "cleans up and hops to configure when Succeeded" do
      expect(sshable).to receive(:d_check).with("promote_postgres").and_return("Succeeded")
      expect(sshable).to receive(:d_clean).with("promote_postgres")
      expect { nx.promote_read_replica }.to hop("configure")
      expect(Semaphore.where(strand_id: postgres_server.id, name: "configure").count).to eq(1)
      expect(Semaphore.where(strand_id: postgres_server.id, name: "configure_metrics").count).to eq(1)
    end

    it "naps if promote command is still running" do
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check promote_postgres").and_return("Unknown")
      expect { nx.promote_read_replica }.to nap(5)
    end
  end

  describe "#prepare_taking_over" do
    it "hops to taking_over" do
      expect { nx.prepare_taking_over }.to hop("taking_over")
    end

    it "locks out clients before taking over if the server holds the lockout" do
      nx.incr_hold_lockout
      expect(sshable).to receive(:_cmd).with("sudo postgres/bin/lockout 18")
      expect { nx.prepare_taking_over }.to hop("taking_over")
    end
  end

  describe "#backfill_wal_archive" do
    let(:minio_cluster) { MinioCluster.create(project_id: Config.postgres_service_project_id, location_id:, name: "pgminio", admin_user: "root", admin_password: "root") }

    it "registers a deadline to reach wait and skips to finalize_taking_over when there is no blob storage" do
      expect(nx).to receive(:register_deadline).with("wait", 10 * 60, message: "finish backfilling WAL archive")
      expect { nx.backfill_wal_archive }.to hop("finalize_taking_over")
    end

    it "starts the backfill if it is not started yet" do
      minio_cluster
      expect(nx).to receive(:register_deadline).with("wait", 10 * 60, message: "finish backfilling WAL archive")
      expect(sshable).to receive(:d_check).with("backfill_wal_archive").and_return("NotStarted")
      expect(sshable).to receive(:d_run).with("backfill_wal_archive", "sudo", "postgres/bin/backfill-wal-archive", "18")
      expect { nx.backfill_wal_archive }.to nap(5)
    end

    it "naps while the backfill is in progress" do
      minio_cluster
      expect(nx).to receive(:register_deadline).with("wait", 10 * 60, message: "finish backfilling WAL archive")
      expect(sshable).to receive(:d_check).with("backfill_wal_archive").and_return("InProgress")
      expect { nx.backfill_wal_archive }.to nap(5)
    end

    it "hops to finalize_taking_over when the backfill succeeds" do
      minio_cluster
      expect(nx).to receive(:register_deadline).with("wait", 10 * 60, message: "finish backfilling WAL archive")
      expect(sshable).to receive(:d_check).with("backfill_wal_archive").and_return("Succeeded")
      expect(sshable).to receive(:d_clean).with("backfill_wal_archive")
      expect { nx.backfill_wal_archive }.to hop("finalize_taking_over")
      expect(Page.from_tag_parts("PGWalArchiveBackfillFailed", server.id)).to be_nil
    end

    it "pages and hops to finalize_taking_over when the backfill fails" do
      minio_cluster
      expect(nx).to receive(:register_deadline).with("wait", 10 * 60, message: "finish backfilling WAL archive")
      expect(sshable).to receive(:d_check).with("backfill_wal_archive").and_return("Failed")
      expect(sshable).to receive(:d_clean).with("backfill_wal_archive")
      expect { nx.backfill_wal_archive }.to hop("finalize_taking_over")
      page = Page.from_tag_parts("PGWalArchiveBackfillFailed", server.id)
      expect(page.severity).to eq("warning")
      expect(page.resource_id).to eq(server.id)
    end
  end

  describe "#cancel_ongoing_backup" do
    it "cancels the timeline's ongoing backup and hops to backfill_wal_archive" do
      standby = create_postgres_server(resource: postgres_resource, timeline: postgres_timeline, is_representative: false)
      postgres_timeline.update(backup_inprogress_server_id: standby.id, backup_from_standby: true)
      expect(nx.postgres_server.timeline.backup_inprogress_server.vm.sshable).to receive(:_cmd)
        .with("sudo postgres/bin/cancel-ongoing-backup").and_return("")

      expect { nx.cancel_ongoing_backup }.to hop("backfill_wal_archive")
      expect(postgres_timeline.reload.backup_inprogress_server_id).to be_nil
    end
  end

  describe "#finalize_taking_over" do
    it "hops to configure" do
      expect { nx.finalize_taking_over }.to hop("configure")
    end

    it "switches to a fresh timeline when a switch was requested on promote" do
      server.incr_switch_timeline_on_promote
      expect(server).to receive(:switch_to_new_timeline).with(parent_id: nil)
      expect { nx.finalize_taking_over }.to hop("configure")
      expect(server.switch_timeline_on_promote_set?(cached: false)).to be false
    end
  end

  describe "#prepare_taking_over of a standby that was cut off before" do
    it "gives a standby that was cut off its archive back, to find a timeline that is not taken" do
      nx.incr_old_primary_blocked
      expect(sshable).to receive(:_cmd).with(/\Asudo rm -f \/etc\/postgresql\/18\/main\/conf.d\/210-cut-off.conf && \{ sudo pkill -HUP/, timeout: 5).and_return("")
      expect { nx.prepare_taking_over }.to hop("taking_over")
    end
  end

  describe "#taking_over" do
    it "triggers promote only after it is recorded that the server may be promoted from now on" do
      expect(sshable).to receive(:d_check).with("promote_postgres").and_return("NotStarted")
      expect(sshable).not_to receive(:d_run)
      expect { nx.taking_over }.to nap(0)
      expect(nx.promote_requested).to be true
      expect(server.reload.synchronization_status).to eq("catching_up")
    end

    it "retries if the promotion cannot be started" do
      refresh_frame(nx, new_frame: {"promote_requested" => true})
      expect(sshable).to receive(:d_check).with("promote_postgres").and_return("NotStarted")
      expect(sshable).to receive(:d_run).and_raise(Errno::ECONNREFUSED)
      expect { nx.taking_over }.to nap(2)
    end

    it "triggers promote if promote command is not sent yet" do
      refresh_frame(nx, new_frame: {"promote_requested" => true})
      expect(sshable).to receive(:d_run).with("promote_postgres", "sudo", "postgres/bin/promote", "18")

      expect(sshable).to receive(:d_check).with("promote_postgres").and_return("NotStarted")
      expect { nx.taking_over }.to nap(0)
    end

    it "retries if promote command is failed" do
      refresh_frame(nx, new_frame: {"promote_requested" => true})
      expect(sshable).to receive(:d_run).with("promote_postgres", "sudo", "postgres/bin/promote", "18")

      expect(sshable).to receive(:d_check).with("promote_postgres").and_return("Failed")
      expect { nx.taking_over }.to nap(2)
    end

    it "updates the metadata and hops to cancel_ongoing_backup if promote command is succeeded" do
      postgres_server
      standby = create_postgres_server(resource: postgres_resource, timeline: postgres_timeline, is_representative: false)
      standby.strand.update(stack: [{"take_over_mode" => "planned"}])
      standby_nx = described_class.new(standby.strand)
      standby_sshable = standby_nx.postgres_server.vm.sshable

      expect(standby_sshable).to receive(:d_check).with("promote_postgres").and_return("Succeeded")

      expect { standby_nx.taking_over }.to hop("cancel_ongoing_backup")

      expect(Semaphore.where(strand_id: standby.id, name: "send_failover_notification").count).to eq(1)

      postgres_server.reload
      expect(Semaphore.where(strand_id: postgres_server.id, name: "destroy").count).to eq(1)
      expect(postgres_server.timeline_access).to eq("fetch")
      expect(postgres_server.synchronization_status).to eq("catching_up")

      standby.reload
      expect(standby.timeline_access).to eq("push")
      expect(standby.is_representative).to be true
      expect(standby.synchronization_status).to eq("ready")
      expect(postgres_timeline.reload.leader).to eq(standby)

      expect(Semaphore.where(strand_id: postgres_resource.id, name: "refresh_dns_record").count).to eq(1)

      [postgres_server, standby].each do |server|
        expect(Semaphore.where(strand_id: server.id, name: "configure").count).to eq(1)
        expect(Semaphore.where(strand_id: server.id, name: "configure_metrics").count).to eq(1)
      end
    end

    it "asks the resource's private link service to reconcile once the promoted standby is the representative" do
      postgres_server
      postgres_resource.update(private_subnet_id: private_subnet.id)
      pls = PrivateLinkService.create(name: "pl", project_id: project.id, location_id:, private_subnet_id: private_subnet.id, postgres_resource_id: postgres_resource.id)
      Strand.create_with_id(pls, prog: "Vnet::Aws::PrivateLinkServiceNexus", label: "wait")
      standby = create_postgres_server(resource: postgres_resource, timeline: postgres_timeline, is_representative: false)
      standby_nx = described_class.new(standby.strand)
      standby_sshable = standby_nx.postgres_server.vm.sshable

      expect(standby_sshable).to receive(:d_check).with("promote_postgres").and_return("InProgress")
      expect { standby_nx.taking_over }.to nap(5)
      expect(pls.reconcile_set?).to be false

      expect(standby_sshable).to receive(:d_check).with("promote_postgres").and_return("Succeeded")
      expect { standby_nx.taking_over }.to hop("cancel_ongoing_backup")
      expect(standby.reload.is_representative).to be true
      expect(pls.reload.reconcile_set?).to be true
    end

    it "skips the WAL archive backfill and hops to finalize_taking_over if the server was upgraded in place" do
      postgres_server.update(version: "17")
      standby = create_postgres_server(resource: postgres_resource, timeline: postgres_timeline, is_representative: false)
      standby.strand.update(stack: [{"take_over_mode" => "planned"}])
      standby_nx = described_class.new(standby.strand)
      standby_sshable = standby_nx.postgres_server.vm.sshable

      expect(standby_sshable).to receive(:d_check).with("promote_postgres").and_return("Succeeded")
      expect(standby_nx).to receive(:register_deadline).with("wait", 10 * 60, message: "finish taking over")

      expect { standby_nx.taking_over }.to hop("finalize_taking_over")

      standby.reload
      expect(standby.timeline_access).to eq("push")
      expect(standby.is_representative).to be true
      expect(Semaphore.where(strand_id: postgres_server.id, name: "destroy").count).to eq(1)
    end

    it "naps if script return unknown status" do
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check promote_postgres").and_return("Unknown")
      expect { nx.taking_over }.to nap(5)
    end

    describe "read_replica" do
      it "updates the representative server, refreshes dns and destroys the old representative_server and hops to configure when read_replica" do
        replica_resource = create_read_replica_resource(parent: postgres_resource)
        replica_server = create_postgres_server(resource: replica_resource, timeline: postgres_timeline, timeline_access: "fetch", is_representative: true)
        replica_server.update(synchronization_status: "catching_up")
        replica_nx = described_class.new(replica_server.strand)

        expect { replica_nx.taking_over }.to hop("configure")
        expect(Semaphore.where(strand_id: replica_server.id, name: "send_failover_notification").all).to be_empty
        expect(replica_server.reload.is_representative).to be true
        expect(replica_server.synchronization_status).to eq("ready")
        expect(Semaphore.where(strand_id: replica_resource.id, name: "refresh_dns_record").count).to eq(1)
        expect(Semaphore.where(strand_id: replica_server.id, name: "configure_metrics").count).to eq(1)
      end

      it "asks the replica resource's private link service to reconcile" do
        replica_resource = create_read_replica_resource(parent: postgres_resource)
        replica_resource.update(private_subnet_id: private_subnet.id)
        pls = PrivateLinkService.create(name: "pl", project_id: project.id, location_id:, private_subnet_id: private_subnet.id, postgres_resource_id: replica_resource.id)
        Strand.create_with_id(pls, prog: "Vnet::Aws::PrivateLinkServiceNexus", label: "wait")
        replica_server = create_postgres_server(resource: replica_resource, timeline: postgres_timeline, timeline_access: "fetch", is_representative: true)
        replica_nx = described_class.new(replica_server.strand)

        expect { replica_nx.taking_over }.to hop("configure")
        expect(pls.reconcile_set?).to be true
      end
    end
  end

  describe "#destroy of a synchronous standby" do
    let(:standby) { create_standby(label: "destroy") }
    let(:sibling) { create_standby }
    let(:standby_nx) { described_class.new(standby.strand) }
    let(:standby_sshable) { standby_nx.postgres_server.vm.sshable }

    before do
      enable_sync_replication
      postgres_server.update(synchronous_standby_ids: Sequel.pg_array([standby.id, sibling.id], :uuid))
    end

    def expect_cut_off
      expect(standby_sshable).to receive(:_cmd).with(/sudo ip route replace unreachable #{postgres_server.vm.private_ipv4_string} && .*#{standby.vm.private_ipv4}/, timeout: 10)
    end

    def expect_position
      expect(standby_sshable).to receive(:_cmd).with(/psql/, stdin: /pg_last_wal_receive_lsn/, timeout: 5)
    end

    it "leaves its final position behind, so that the primary can still be replaced" do
      postgres_server.update(fenced_standby_lsns: Sequel.pg_jsonb_wrap({sibling.id => "00000001/1/4"}))
      expect_cut_off.and_return("")
      expect_position.and_return("t,1/5,1/5,00000001\n")
      expect { standby_nx.destroy }.to hop("wait_children_destroy")
      expect(postgres_server.reload.fenced_standby_lsns).to eq({sibling.id => "00000001/1/4", standby.id => "00000001/1/5"})
      expect(postgres_server.unproven_take_over_reason(sibling, {sibling.id => "00000001/1/5", **postgres_server.fenced_standby_lsns.slice(standby.id)})).to be_nil
      expect { described_class.new(standby.strand.reload).destroy }.to hop("wait_children_destroy")
    end

    it "waits while its position is not known, until the primary has stopped counting on it" do
      expect_cut_off.and_raise(Errno::ECONNREFUSED)
      expect { standby_nx.destroy }.to nap(5)
      expect(standby_nx.deadline_target).to eq("destroy_vm_and_pg")

      postgres_server.update(synchronous_standby_ids: Sequel.pg_array([sibling.id], :uuid))
      expect { described_class.new(standby.strand.reload).destroy }.to hop("wait_children_destroy")
    end

    it "does not wait for a primary that is in service for more than two minutes" do
      refresh_frame(standby_nx, new_frame: {"leaving_since" => Time.now.to_i - 121})
      {"unavailable" => false, "wait_lockout_attempt" => false, "wait" => true}.each do |label, leaves|
        postgres_server.strand.update(label:)
        nexus = described_class.new(standby.strand.reload)
        expect(nexus.postgres_server.vm.sshable).to receive(:_cmd).and_raise(Errno::ECONNREFUSED)
        expect { nexus.destroy }.to(leaves ? hop("wait_children_destroy") : nap(5))
      end
    end

    it "does not wait if the primary or the whole resource is deleted as well" do
      expect(standby_sshable).not_to receive(:_cmd)
      postgres_server.incr_destroy
      expect { standby_nx.destroy }.to hop("wait_children_destroy")
      postgres_server.decr_destroy
      postgres_resource.incr_destroy
      expect { described_class.new(standby.strand.reload).destroy }.to hop("wait_children_destroy")
      postgres_resource.decr_destroy
      postgres_resource.incr_destroying
      expect { described_class.new(standby.strand.reload).destroy }.to hop("wait_children_destroy")
      PostgresResource.dataset.where(id: postgres_resource.id).delete(force: true)
      expect { described_class.new(standby.strand.reload).destroy }.to hop("wait_children_destroy")
    end
  end

  describe "#destroy" do
    it "stops the VM of an old primary whose fence would not survive a host reboot" do
      server.vm.update(vm_host_id: create_vm_host(location_id:).id)
      {{} => false, {"locked_out" => true, "fenced_by" => "pg_stop"} => false, {"locked_out" => true, "fenced_by" => "host_routing"} => true, {"locked_out" => true} => true}.each do |frame, stop|
        refresh_frame(nx, new_frame: frame)
        expect { nx.destroy }.to hop("wait_children_destroy")
        expect(server.vm.stop_set?(cached: false)).to be stop
        server.vm.decr_stop
      end
    end

    it "deletes resources and exits" do
      child = st.add_child(prog: "BootstrapRhizome", label: "start")
      pg_server_child = st.add_child(prog: "Postgres::PostgresServerNexus", label: "restart")

      expect { nx.destroy }.to hop("wait_children_destroy")

      expect(Semaphore.where(strand_id: child.id, name: "destroy").count).to eq(1)
      expect(Semaphore.where(strand_id: pg_server_child.id, name: "destroy").count).to eq(0)
    end
  end

  describe "#wait_children_destroy" do
    it "naps if children exist" do
      st.add_child(prog: "BootstrapRhizome", label: "start")
      expect { nx.wait_children_destroy }.to nap(30)
    end

    it "hops if all children have exited" do
      expect { nx.wait_children_destroy }.to hop("destroy_vm_and_pg")
    end
  end

  describe "#destroy_vm_and_pg" do
    before do
      expect(sshable).to receive(:_cmd).with("sudo dmesg --time-format iso | tail -200", hash_including(log: false)).and_return("")
    end

    it "deletes resources and exits" do
      vm = postgres_server.vm

      expect { nx.destroy_vm_and_pg }.to exit({"msg" => "postgres server is deleted"})

      expect(Semaphore.where(strand_id: vm.id, name: "destroy").count).to eq(1)
      expect(postgres_server.exists?).to be false
    end

    it "detaches the blob storage policy for the current timeline before destroying the server" do
      expect(server).to receive(:detach_s3_policy).with(server.timeline)

      expect { nx.destroy_vm_and_pg }.to exit({"msg" => "postgres server is deleted"})
    end

    it "increments configure on the representative server when it is a different server" do
      postgres_server.update(is_representative: false)
      representative_server = create_postgres_server(resource: postgres_resource, timeline: postgres_timeline, is_representative: true)

      expect { nx.destroy_vm_and_pg }.to exit({"msg" => "postgres server is deleted"})

      expect(Semaphore.where(strand_id: representative_server.id, name: "configure").count).to eq(1)
    end

    it "does not crash when this server is the representative server" do
      # postgres_server is the representative server (is_representative: true by default)
      expect { nx.destroy_vm_and_pg }.to exit({"msg" => "postgres server is deleted"})
    end

    it "removes port 22 from the internal firewall when the last single-NIC server is gone" do
      gcp_location = Location[name: "gcp-us-central1"]
      mgmt_subnet = PrivateSubnet.create(name: PrivateSubnet::GCP_MANAGEMENT_SUBNET_NAME, project_id: service_project.id,
        location_id: gcp_location.id, net4: "100.64.0.0/20", net6: "fd1b:9793:dcef:cd0e::/64")
      Strand.create_with_id(mgmt_subnet, prog: "Vnet::Gcp::SubnetNexus", label: "wait")
      standby = create_postgres_server(resource: postgres_resource, timeline: postgres_timeline, is_representative: false)
      Prog::Vnet::NicNexus.assemble(mgmt_subnet.id, name: "#{standby.vm.name}-mgmt-nic", is_management: true).subject.update(vm_id: standby.vm.id)
      gcp_subnet = PrivateSubnet.create(name: "pg-gcp-subnet", project:, location_id: gcp_location.id,
        net4: "172.0.4.0/26", net6: "fdfa:b5aa:14a3:4a41::/64")
      gcp_vpc = GcpVpc.create(project_id: project.id, location_id: gcp_location.id, name: "ubicloud-vpc")
      Strand.create_with_id(gcp_vpc, prog: "Vnet::Gcp::VpcNexus", label: "wait")
      DB[:private_subnet_gcp_vpc].insert(private_subnet_id: gcp_subnet.id, gcp_vpc_id: gcp_vpc.id)
      firewall = Firewall.create(name: "#{postgres_resource.ubid}-internal-firewall", location: gcp_location, project: service_project)
      firewall.replace_firewall_rules([
        {cidr: "1.2.3.4/32", port_range: Sequel.pg_range(22..22)},
        {cidr: "172.0.4.0/26", port_range: Sequel.pg_range(5432..5432)},
      ])
      postgres_resource.update(location_id: gcp_location.id, private_subnet_id: gcp_subnet.id)

      expect { nx.destroy_vm_and_pg }.to exit({"msg" => "postgres server is deleted"})
      expect(firewall.reload.firewall_rules.map { it.port_range.begin }).to eq([5432])
      expect(Semaphore.where(strand_id: gcp_vpc.id, name: "update_firewall_rules").count).to eq(1)
    end

    it "does not crash when the resource row is already deleted" do
      # PostgresResourceNexus#wait_children_destroyed deletes the resource row
      # before server strands finish; delete it for real (a stubbed nx.resource
      # would not exercise the model-level dispatch through postgres_server).
      PostgresResource.dataset.where(id: postgres_resource.id).delete(force: true)
      expect { nx.destroy_vm_and_pg }.to exit({"msg" => "postgres server is deleted"})
    end

    it "resolves server-keyed pages so they do not orphan after the server is gone" do
      tags = %w[PGDiskUsageHigh PGRootDiskUsageHigh PGArchivalBacklogHigh PGMetricsBacklogHigh PGIOThrottleStale PGInitializeDatabaseFromBackupFailed PGReplicaLagHigh PGWalArchiveBackfillFailed]
      pages = tags.map { Prog::PageNexus.assemble("#{postgres_server.ubid} #{it}", [it, postgres_server.id], postgres_server.ubid, resource_id: postgres_server.id).subject }
      pages << Prog::PageNexus.assemble("#{postgres_server.ubid} has an expired deadline!", ["Deadline", postgres_server.id, "Postgres::PostgresServerNexus", "wait"], postgres_server.ubid, resource_id: postgres_server.id).subject
      decoy = Prog::PageNexus.assemble("#{postgres_resource.ubid} PostgresUpgradeFailed", ["PostgresUpgradeFailed", postgres_resource.id], postgres_resource.ubid, resource_id: postgres_resource.id).subject

      expect { nx.destroy_vm_and_pg }.to exit({"msg" => "postgres server is deleted"})

      pages.each do |page|
        expect(Semaphore.where(strand_id: page.id, name: "resolve").count).to eq(1)
      end
      expect(Semaphore.where(strand_id: decoy.id, name: "resolve").count).to eq(0)
    end

    it "resolves a page that predates resource_id and carries the server id only in its tag" do
      legacy = Page.create(tag: Page.generate_tag(["PGMonitoringAccessDenied", postgres_server.id]))
      Strand.create_with_id(legacy, prog: "PageNexus", label: "wait")

      expect { nx.destroy_vm_and_pg }.to exit({"msg" => "postgres server is deleted"})

      expect(Semaphore.where(strand_id: legacy.id, name: "resolve").count).to eq(1)
    end
  end

  describe "#destroy_vm_and_pg rescue" do # split out from #destroy_vm_and_pg to opt-out of before
    it "proceeds when dmesg raises an SSH error" do
      expect(sshable).to receive(:_cmd).with("sudo dmesg --time-format iso | tail -200", hash_including(log: false)).and_raise(Sshable::SshError.new("cmd", "", "", 1, nil))
      expect { nx.destroy_vm_and_pg }.to exit({"msg" => "postgres server is deleted"})
    end
  end

  describe "#available?" do
    before do
      expect(sshable).to receive(:invalidate_cache_entry)
    end

    it "returns true if the resource is upgrading" do
      server.update(version: "17")
      expect(server.resource).to receive(:upgrade_candidate_server).and_return(server)
      expect(nx.available?).to be(true)
    end

    it "returns true if health check is successful" do
      expect(server).to receive(:_run_query).with("SELECT 1", user: "postgres", dbname: "postgres").and_return("1")
      expect(nx.available?).to be(true)
    end

    describe "when Postgres does not answer" do
      let(:log_command) { a_string_matching(/find.*-mmin -5.*sort -n.*tail -q -n 50.*grep.*redo in progress/) }
      let(:recovery_line) { "2026-01-28 00:10:10 UTC [12:4] LOG:  redo in progress, elapsed time: 10.00 s, current LSN: 0/3000000\n" }
      let(:probe_line) { "2026-01-28 00:10:11 UTC [15:2] DETAIL:  Consistent recovery state has not been yet reached.\n" }
      let(:ready_line) { "2026-01-28 00:10:20 UTC [10:6] LOG:  database system is ready to accept connections\n" }

      def fail_query(stderr)
        expect(server).to receive(:_run_query).with("SELECT 1", user: "postgres", dbname: "postgres").and_raise(Sshable::SshError.new("psql", "", stderr, 2, nil))
      end

      ["No such file or directory", "Connection refused"].each do |reason|
        it "returns false without a look at the log if the connection fails with #{reason}" do
          fail_query("psql: error: connection to server on socket \"/var/run/postgresql/.s.PGSQL.5432\" failed: #{reason}\n\tIs the server running locally and accepting connections on that socket?\n")
          expect(sshable).not_to receive(:_cmd)
          expect(nx.available?).to be(false)
        end
      end

      it "looks at the log if the connection fails for another reason" do
        fail_query("psql: error: connection to server on socket \"/var/run/postgresql/.s.PGSQL.5432\" failed: Resource temporarily unavailable\n\tIs the server running locally and accepting connections on that socket?\n")
        expect(sshable).to receive(:_cmd).with(log_command).and_return(recovery_line)
        expect(nx.available?).to be(true)
      end

      it "returns true if the database is in crash recovery" do
        fail_query("psql: error: failed: FATAL:  the database system is not yet accepting connections\nDETAIL:  Consistent recovery state has not been yet reached.\n")
        expect(sshable).to receive(:_cmd).with(log_command).and_return(recovery_line + probe_line)
        expect(nx.available?).to be(true)
      end

      ["starting up", "in recovery mode", "not yet accepting connections"].each do |state|
        it "returns true if the recovery ends after Postgres answered that it is #{state}" do
          fail_query("psql: error: failed: FATAL:  the database system is #{state}\n")
          expect(sshable).to receive(:_cmd).with(log_command).and_return(recovery_line + ready_line)
          expect(nx.available?).to be(true)
        end
      end

      it "returns false if the recovery is over" do
        fail_query("psql: error: failed: FATAL:  the database system is shutting down\n")
        expect(sshable).to receive(:_cmd).with(log_command).and_return(recovery_line + probe_line + ready_line)
        expect(nx.available?).to be(false)
      end

      it "returns false if the recovery is over and the error has no output" do
        fail_query(nil)
        expect(sshable).to receive(:_cmd).with(log_command).and_return(recovery_line + probe_line + ready_line)
        expect(nx.available?).to be(false)
      end

      [
        "LOG:  terminating any other active server processes\n",
        "LOG:  database system was interrupted; last known up at 2026-01-28 00:10:20 UTC\n",
        "DETAIL:  Consistent recovery state has not been yet reached.\n",
      ].each do |line|
        it "returns true if another recovery follows with #{line.strip}" do
          fail_query(nil)
          expect(sshable).to receive(:_cmd).with(log_command).and_return(recovery_line + ready_line + line)
          expect(nx.available?).to be(true)
        end
      end

      it "returns false if no line shows a recovery" do
        fail_query(nil)
        expect(sshable).to receive(:_cmd).with(log_command).and_return("LOG:  database system was interrupted; last known up at 2026-01-28 00:10:20 UTC\n")
        expect(nx.available?).to be(false)
      end

      it "returns false if the log has none of the lines" do
        fail_query(nil)
        expect(sshable).to receive(:_cmd).with(log_command).and_return("")
        expect(nx.available?).to be(false)
      end

      it "returns false if the log cannot be read either" do
        expect(server).to receive(:_run_query).with("SELECT 1", user: "postgres", dbname: "postgres").and_raise(IOError)
        expect(sshable).to receive(:_cmd).with(log_command).and_raise(Sshable::SshError.new("find", "", "", 1, nil))
        expect(nx.available?).to be(false)
      end
    end
  end

  describe "#daemonized_restart" do
    it "cleans up and returns true when restart succeeded" do
      expect(sshable).to receive(:d_check).with("postgres_restart").and_return("Succeeded")
      expect(sshable).to receive(:d_clean).with("postgres_restart")
      expect(nx.daemonized_restart).to be true
    end

    it "starts the restart and returns false when not started" do
      expect(sshable).to receive(:d_check).with("postgres_restart").and_return("NotStarted")
      expect(sshable).to receive(:d_run).with("postgres_restart", "sudo", "postgres/bin/restart", postgres_server.version)
      expect(nx.daemonized_restart).to be false
    end

    it "starts the restart and returns false when failed" do
      expect(sshable).to receive(:d_check).with("postgres_restart").and_return("Failed")
      expect(sshable).to receive(:d_run).with("postgres_restart", "sudo", "postgres/bin/restart", postgres_server.version)
      expect(nx.daemonized_restart).to be false
    end

    it "returns false when restart is in progress" do
      expect(sshable).to receive(:d_check).with("postgres_restart").and_return("InProgress")
      expect(nx.daemonized_restart).to be false
    end

    it "logs and returns false when the host is unreachable" do
      expect(sshable).to receive(:d_check).with("postgres_restart").and_raise(Net::SSH::Disconnect)
      expect(Clog).to receive(:emit).with("Postgres restart failed", instance_of(Hash)).and_call_original
      expect(nx.daemonized_restart).to be false
    end
  end

  describe "network metering" do
    before { allow(Config).to receive(:control_plane_outbound_cidrs).and_return(["0.0.0.0/0", "::/0"]) }

    describe "#network_metering_control_plane_cidrs" do
      it "drops 0.0.0.0/0 and ::/0 supernets and partitions the rest by IP version" do
        expect(Config).to receive(:control_plane_outbound_cidrs).and_return(["0.0.0.0/0", "::/0", "3.143.188.173/32", "2600:1f14::/56"])
        expect(nx.network_metering_control_plane_cidrs).to eq({"v4" => ["3.143.188.173/32"], "v6" => ["2600:1f14::/56"]})
      end

      it "returns empty lists when only supernets are configured" do
        expect(nx.network_metering_control_plane_cidrs).to eq({"v4" => [], "v6" => []})
      end
    end

    describe "#network_metering_rules" do
      it "returns the six default rules with priorities in ascending order" do
        ids = nx.network_metering_rules("aws", {}).map { |r| r["id"] }
        expect(ids).to contain_exactly("internal", "control_plane", "excluded_svc", "intra_region", "inter_region_t1", "public_internet")
      end

      it "bakes partition cidrs into provider-source rules" do
        parts = {"intra_region" => {"v4" => ["3.248.0.0/13"], "v6" => []},
                 "inter_region_t1" => {"v4" => ["13.124.0.0/16"], "v6" => []},
                 "excluded_svc" => {"v4" => ["52.218.0.0/17"], "v6" => []}}
        rules = nx.network_metering_rules("aws", parts).to_h { |r| [r["id"], r["cidrs"]] }
        expect(rules["intra_region"]).to eq(parts["intra_region"])
        expect(rules["inter_region_t1"]).to eq(parts["inter_region_t1"])
        expect(rules["excluded_svc"]).to eq(parts["excluded_svc"])
      end
    end

    describe "#network_metering_config" do
      it "composes config with cidrs from provider_ip_range rows" do
        ProviderIpRange.create(location_id: postgres_server.resource.location_id, bucket_id: "intra_region", ip_version: 4, cidrs: Sequel.pg_array(["3.248.0.0/13"], :cidr))
        cfg = nx.network_metering_config("aws")
        expect(cfg["version"]).to eq(1)
        expect(cfg["region"]).to eq(postgres_server.resource.location.metering_region)
        expect(cfg["provider"]).to eq("aws")
        priorities = cfg["rules"].map { |r| r["priority"] }
        expect(priorities).to eq(priorities.sort)
        expect(cfg["rules"].find { |r| r["id"] == "intra_region" }["cidrs"]["v4"]).to eq(["3.248.0.0/13"])
      end
    end

    describe "#install_network_metering" do
      it "no-ops when the pg_network_metering_enabled flag is off" do
        expect(sshable).not_to receive(:_cmd)
        nx.install_network_metering("aws")
      end

      context "when the flag is on" do
        before { allow(Config).to receive(:pg_network_metering_enabled).and_return(true) }

        it "no-ops on metal providers" do
          expect(sshable).not_to receive(:_cmd)
          nx.install_network_metering("hetzner")
        end

        it "writes config and delegates apply to rhizome" do
          expect(sshable).to receive(:_cmd).with("sudo install -d -m 0755 /etc/pg-metering")
          expect(sshable).to receive(:write_file).with(described_class::NETWORK_METERING_CONFIG_PATH, kind_of(String))
          expect(sshable).to receive(:_cmd).with("sudo /home/ubi/postgres/bin/apply-metering-config")
          nx.install_network_metering("aws")
        end
      end
    end
  end
end
