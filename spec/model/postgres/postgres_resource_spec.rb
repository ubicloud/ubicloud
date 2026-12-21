# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe PostgresResource do
  subject(:postgres_resource) {
    pr = described_class.create(
      name: "pg-name",
      superuser_password: "dummy-password",
      ha_type: "none",
      target_version: "17",
      location_id:,
      project_id: project.id,
      user_config: {},
      pgbouncer_user_config: {},
      target_vm_size: "standard-2",
      target_storage_size_gib: 64,
    )
    fw = Firewall.create(name: pr.ubid + "-internal-firewall", project_id: project.id, location_id:)
    fw.associate_with_private_subnet(private_subnet)

    Strand.create_with_id(pr, prog: "Postgres::PostgresResourceNexus", label: "wait")
    pr
  }

  let(:project) { Project.create(name: "pg-test-project") }
  let(:location_id) { Location::HETZNER_FSN1_ID }
  let(:location) { Location[location_id] }
  let(:timeline) { create_postgres_timeline(location_id:) }
  let(:private_subnet) {
    PrivateSubnet.create(
      name: "pg-subnet", project_id: project.id, location_id:,
      net4: "172.0.0.0/26", net6: "fdfa:b5aa:14a3:4a3d::/64",
    )
  }

  it "#uses_publicly_signed_certificates? is only true if all conditions are met" do
    expect(postgres_resource.uses_publicly_signed_certificates?).to be false

    postgres_project = Project.create(name: "pg-service-project")
    expect(Config).to receive(:postgres_service_project_id).and_return(postgres_project.id).at_least(:once)
    expect(Config).to receive(:acme_email).and_return("acme@example.com").exactly(5)
    postgres_resource.hostname_version = "v3"
    dns_zone = DnsZone.create(project_id: postgres_project.id, name: "pg.ubicloud.app")
    expect(postgres_resource.uses_publicly_signed_certificates?).to be true

    postgres_resource.location.dns_suffix = ".eu"
    expect(postgres_resource.uses_publicly_signed_certificates?).to be false
    postgres_resource.location.dns_suffix = nil

    postgres_resource.project.set_ff_postgres_hostname_override(true)
    expect(postgres_resource.uses_publicly_signed_certificates?).to be false
    postgres_resource.project.set_ff_postgres_hostname_override(false)

    postgres_resource.hostname_version = "v2"
    expect(postgres_resource.uses_publicly_signed_certificates?).to be false
    postgres_resource.hostname_version = "v3"

    dns_zone.destroy
    postgres_resource.instance_variable_set(:@dns_zone, nil)
    expect(postgres_resource.uses_publicly_signed_certificates?).to be false
    DnsZone.create(project_id: postgres_project.id, name: "pg.ubicloud.app")

    expect(postgres_resource.uses_publicly_signed_certificates?).to be true
    expect(Config).to receive(:acme_email).and_return(nil)
    expect(postgres_resource.uses_publicly_signed_certificates?).to be false
  end

  it "returns connection string without ubid qualifier" do
    expect(postgres_resource).to receive(:dns_zone).and_return("something").at_least(:once)
    expect(postgres_resource).to receive(:hostname_version).and_return("v1").at_least(:once)
    expect(postgres_resource.connection_string).to eq("postgres://postgres:dummy-password@pg-name.postgres.ubicloud.com:5432/postgres?sslmode=require&channel_binding=require")
  end

  it "returns connection string with ubid qualifier" do
    postgres_resource.update(hostname_version: "v2")
    expect(postgres_resource).to receive(:dns_zone).and_return("something").at_least(:once)
    expect(postgres_resource.connection_string).to eq("postgres://postgres:dummy-password@pg-name.#{postgres_resource.ubid}.postgres.ubicloud.com:5432/postgres?sslmode=require&channel_binding=require")
  end

  it "returns connection string for publicly signed certificates" do
    postgres_resource.update(hostname_version: "v3")
    postgres_project = Project.create(name: "pg-service-project")
    expect(Config).to receive(:postgres_service_project_id).and_return(postgres_project.id)
    DnsZone.create(project_id: postgres_project.id, name: "pg.ubicloud.app")
    expect(Config).to receive(:acme_email).and_return("acme@example.com")
    expect(postgres_resource.connection_string).to eq("postgres://postgres:dummy-password@pg-name.#{postgres_resource.ubid}.pg.ubicloud.app:5432/postgres?sslmode=verify-full&channel_binding=require&sslrootcert=system")
  end

  it "returns private connection string with ubid qualifier" do
    postgres_resource.update(hostname_version: "v2")
    expect(postgres_resource).to receive(:dns_zone).and_return("something").at_least(:once)
    expect(postgres_resource.private_connection_string).to eq("postgres://postgres:dummy-password@private.pg-name.#{postgres_resource.ubid}.postgres.ubicloud.com:5432/postgres?sslmode=require&channel_binding=require")
  end

  it "returns private connection string for publicly signed certificates" do
    postgres_resource.update(hostname_version: "v3")
    postgres_project = Project.create(name: "pg-service-project")
    expect(Config).to receive(:postgres_service_project_id).and_return(postgres_project.id)
    DnsZone.create(project_id: postgres_project.id, name: "pg.ubicloud.app")
    expect(Config).to receive(:acme_email).and_return("acme@example.com")
    expect(postgres_resource.private_connection_string).to eq("postgres://postgres:dummy-password@pg-name.#{postgres_resource.ubid}.private.pg.ubicloud.app:5432/postgres?sslmode=verify-full&channel_binding=require&sslrootcert=system")
  end

  it "returns connection string with ip address if config is not set" do
    vm = create_hosted_vm(project, private_subnet, "pg-vm")
    PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm.id, is_representative: true, synchronization_status: "ready", timeline_access: "push", version: "17")
    AssignedVmAddress.create(dst_vm_id: vm.id, ip: "1.2.3.4/32")
    expect(postgres_resource.connection_string).to eq("postgres://postgres:dummy-password@1.2.3.4:5432/postgres?sslmode=require&channel_binding=require")
  end

  it "returns replication_connection_string for hostname version v1" do
    postgres_resource.update(hostname_version: "v1")
    expect(postgres_resource).to receive(:dns_zone).and_return(instance_double(DnsZone)).at_least(:once)
    s = postgres_resource.replication_connection_string(application_name: "pgubidstandby")
    expect(s).to include("ubi_replication@private.pg-name.postgres.ubicloud.com", "application_name=pgubidstandby", "sslcert=/etc/ssl/certs/client.crt", "tcp_user_timeout=30000")
    postgres_resource.set(root_cert_1: "rc1", root_cert_2: "rc2")
    s = postgres_resource.replication_connection_string(application_name: "pgubidstandby")
    expect(s).to include("ubi_replication@private.pg-name.postgres.ubicloud.com", "application_name=pgubidstandby", "sslcert=/etc/ssl/certs/client.crt", "tcp_user_timeout=30000", "sslrootcert=/etc/ssl/certs/server-ca.crt")
  end

  it "returns replication_connection_string for hostname version v2" do
    postgres_resource.update(hostname_version: "v2")
    expect(postgres_resource).to receive(:dns_zone).and_return(instance_double(DnsZone)).at_least(:once)
    s = postgres_resource.replication_connection_string(application_name: "pgubidstandby")
    expect(s).to include("ubi_replication@private.pg-name.#{postgres_resource.ubid}.postgres.ubicloud.com", "application_name=pgubidstandby", "sslcert=/etc/ssl/certs/client.crt", "tcp_user_timeout=30000")
    postgres_resource.set(root_cert_1: "rc1", root_cert_2: "rc2")
    s = postgres_resource.replication_connection_string(application_name: "pgubidstandby")
    expect(s).to include("ubi_replication@private.pg-name.#{postgres_resource.ubid}.postgres.ubicloud.com", "application_name=pgubidstandby", "sslcert=/etc/ssl/certs/client.crt", "tcp_user_timeout=30000", "sslrootcert=/etc/ssl/certs/server-ca.crt")
  end

  it "returns replication_connection_string with ip when no dns_zone exists" do
    vm = create_hosted_vm(project, private_subnet, "pg-vm")
    PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm.id, is_representative: true, synchronization_status: "ready", timeline_access: "push", version: "17")
    vm.nics.first.update(private_ipv4: "172.0.0.9/32")
    expect(postgres_resource.dns_zone).to be_nil
    s = postgres_resource.replication_connection_string(application_name: "pgubidstandby")
    expect(s).to include("ubi_replication@172.0.0.9", "application_name=pgubidstandby", "sslcert=/etc/ssl/certs/client.crt", "tcp_user_timeout=30000")
  end

  it "returns replication_connection_string for hostname version v3 without root CAs" do
    expect(postgres_resource).to receive(:dns_zone).and_return(instance_double(DnsZone)).at_least(:once)
    postgres_resource.update(hostname_version: "v3", root_cert_1: nil, root_cert_2: nil)
    s = postgres_resource.replication_connection_string(application_name: "pgubidstandby")
    expect(s).to include("ubi_replication@pg-name.#{postgres_resource.ubid}.private.pg.ubicloud.app", "application_name=pgubidstandby", "sslcert=/etc/ssl/certs/client.crt", "tcp_user_timeout=30000", "sslrootcert=system")
  end

  it "returns internal_firewall_rules with SSH from control plane, subnet ports 5432/6432, and configured external CIDRs" do
    allow(Config).to receive_messages(control_plane_outbound_cidrs: ["1.2.3.4/32"], postgres_internal_firewall_cidrs: ["5.6.7.8/32"])

    postgres_resource.update(private_subnet_id: private_subnet.id)
    rendered = postgres_resource.internal_firewall_rules.map { "#{it[:cidr]}:#{it[:port_range].to_range}" }
    expect(rendered).to contain_exactly(
      "1.2.3.4/32:22..22",
      "#{private_subnet.net4}:5432..5432",
      "#{private_subnet.net4}:6432..6432",
      "#{private_subnet.net6}:5432..5432",
      "#{private_subnet.net6}:6432..6432",
      "5.6.7.8/32:5432..5432",
      "5.6.7.8/32:6432..6432",
    )
  end

  describe "#mgmt_ssh_via_user_security_group?" do
    it "is true off AWS, keeping port 22 in the internal firewall" do
      postgres_resource.update(private_subnet_id: private_subnet.id)
      expect(postgres_resource.mgmt_ssh_via_user_security_group?).to be true
    end

    context "when on AWS" do
      let(:aws_location) {
        Location.create(name: "us-west-2", provider: "aws", display_name: "aws-us-west-2sg",
          ui_name: "AWS US West 2 SG", visible: true)
      }
      let(:aws_subnet) {
        PrivateSubnet.create(name: "aws-sg-subnet", project_id: project.id, location_id: aws_location.id,
          net4: "172.0.2.0/26", net6: "fdfa:b5aa:14a3:4a3f::/64")
      }
      let(:aws_timeline) { create_postgres_timeline(location_id: aws_location.id) }
      let(:aws_resource) {
        described_class.create(
          name: "pg-aws-sg", superuser_password: "dummy-password", ha_type: "none",
          target_version: "17", location_id: aws_location.id, project_id: project.id,
          user_config: {}, pgbouncer_user_config: {}, target_vm_size: "standard-2",
          target_storage_size_gib: 64, private_subnet_id: aws_subnet.id,
        )
      }

      def create_aws_server(name, with_mgmt_nic:)
        vm = Prog::Vm::Nexus.assemble_with_sshable(
          project.id, name:, private_subnet_id: aws_subnet.id,
          location_id: aws_location.id, unix_user: "ubi", boot_image: "ami-12345678",
        ).subject
        if with_mgmt_nic
          Prog::Vnet::NicNexus.assemble(aws_subnet.id, name: "#{name}-mgmt-nic", is_management: true).subject.update(vm_id: vm.id)
        end
        PostgresServer.create(timeline: aws_timeline, resource_id: aws_resource.id, vm_id: vm.id,
          synchronization_status: "ready", timeline_access: "push", version: "17")
      end

      describe "#aws_ssh_ipv6?" do
        it "is false for a non-AWS resource" do
          expect(postgres_resource.aws_ssh_ipv6?).to be false
        end

        it "is false when the feature flag is off" do
          PrivateSubnetAwsResource.create_with_id(aws_subnet.id, user_security_group_id: "sg-user", mgmt_security_group_id: "sg-mgmt")
          expect(aws_resource.aws_ssh_ipv6?).to be false
        end

        it "is false when the subnet lacks a dedicated mgmt security group" do
          project.set_ff_postgres_aws_ssh_ipv6(true)
          PrivateSubnetAwsResource.create_with_id(aws_subnet.id, user_security_group_id: "sg-shared", mgmt_security_group_id: "sg-shared")
          expect(aws_resource.aws_ssh_ipv6?).to be false
        end

        it "is true when the flag is on and a dedicated mgmt group exists" do
          project.set_ff_postgres_aws_ssh_ipv6(true)
          PrivateSubnetAwsResource.create_with_id(aws_subnet.id, user_security_group_id: "sg-user", mgmt_security_group_id: "sg-mgmt")
          expect(aws_resource.aws_ssh_ipv6?).to be true
        end
      end

      it "is false with no servers yet, so new resources omit port 22" do
        expect(aws_resource.mgmt_ssh_via_user_security_group?).to be false
        expect(aws_resource.internal_firewall_rules.select { it[:port_range].to_range.cover?(22) }).to be_empty
      end

      it "is true when the subnet has no aws resource record" do
        create_aws_server("aws-sg-vm1", with_mgmt_nic: true)
        expect(aws_resource.mgmt_ssh_via_user_security_group?).to be true
      end

      it "is true while the legacy shared group serves both roles" do
        create_aws_server("aws-sg-vm1", with_mgmt_nic: true)
        PrivateSubnetAwsResource.create_with_id(aws_subnet.id, user_security_group_id: "sg-shared", mgmt_security_group_id: "sg-shared")
        expect(aws_resource.mgmt_ssh_via_user_security_group?).to be true
      end

      it "is true while a server lacks a management NIC" do
        PrivateSubnetAwsResource.create_with_id(aws_subnet.id, user_security_group_id: "sg-user", mgmt_security_group_id: "sg-mgmt")
        create_aws_server("aws-sg-vm1", with_mgmt_nic: true)
        create_aws_server("aws-sg-vm2", with_mgmt_nic: false)
        expect(aws_resource.mgmt_ssh_via_user_security_group?).to be true
      end

      it "is false once every server has a management NIC and the mgmt group is dedicated" do
        PrivateSubnetAwsResource.create_with_id(aws_subnet.id, user_security_group_id: "sg-user", mgmt_security_group_id: "sg-mgmt")
        create_aws_server("aws-sg-vm1", with_mgmt_nic: true)
        expect(aws_resource.mgmt_ssh_via_user_security_group?).to be false
        expect(aws_resource.internal_firewall_rules.select { it[:port_range].to_range.cover?(22) }).to be_empty
      end
    end
  end

  it "requests no management NIC on metal" do
    expect(postgres_resource.ensure_management_subnet).to be_nil
    expect(postgres_resource.use_separate_management_nic?).to be false
    expect(postgres_resource.management_nic_use_eip?).to be true
  end

  context "with a GCP location" do
    let(:gcp_location) { Location[name: "gcp-us-central1"] }
    let(:service_project) { Project.create(name: "pg-service-project") }
    let(:gcp_resource) {
      described_class.create(
        name: "pg-gcp", superuser_password: "dummy-password", ha_type: "none",
        target_version: "17", location_id: gcp_location.id, project_id: project.id,
        user_config: {}, pgbouncer_user_config: {}, target_vm_size: "c4a-standard-lssd-4",
        target_storage_size_gib: 64,
      )
    }

    def create_management_subnet(label: "wait")
      ps = PrivateSubnet.create(name: PrivateSubnet::GCP_MANAGEMENT_SUBNET_NAME, project_id: service_project.id,
        location_id: gcp_location.id, net4: "100.64.0.0/20", net6: "fd1b:9793:dcef:cd0e::/64")
      Strand.create_with_id(ps, prog: "Vnet::Gcp::SubnetNexus", label:)
      ps
    end

    def create_gcp_server(name, private_subnet_id: nil)
      vm = Prog::Vm::Nexus.assemble_with_sshable(project.id, name:, location_id: gcp_location.id, private_subnet_id:,
        unix_user: "ubi", boot_image: "ubuntu-jammy", size: "c4a-standard-lssd-4", arch: "arm64").subject
      PostgresServer.create(timeline: create_postgres_timeline(location_id: gcp_location.id), resource_id: gcp_resource.id,
        vm_id: vm.id, synchronization_status: "ready", timeline_access: "push", version: "17")
      vm
    end

    def add_management_nic(vm, mgmt_subnet)
      Prog::Vnet::NicNexus.assemble(mgmt_subnet.id, name: "#{vm.name}-mgmt-nic", is_management: true).subject.update(vm_id: vm.id)
    end

    before do
      allow(Config).to receive(:postgres_service_project_id).and_return(service_project.id)
    end

    describe "#use_separate_management_nic?" do
      it "is true with the Config or the project flag once the management subnet is ready" do
        create_management_subnet
        expect(gcp_resource.use_separate_management_nic?).to be false

        allow(Config).to receive(:gcp_postgres_dual_nic).and_return(true)
        expect(gcp_resource.use_separate_management_nic?).to be true

        allow(Config).to receive(:gcp_postgres_dual_nic).and_return(false)
        gcp_resource.project.set_ff_postgres_gcp_dual_nic(true)
        expect(gcp_resource.use_separate_management_nic?).to be true
      end

      it "is true with the use_dual_nic semaphore once the management subnet is ready" do
        create_management_subnet
        Strand.create_with_id(gcp_resource, prog: "Postgres::PostgresResourceNexus", label: "wait")
        expect(gcp_resource.use_separate_management_nic?).to be false

        gcp_resource.incr_use_dual_nic
        expect(gcp_resource.reload.use_separate_management_nic?).to be true
      end

      it "is false with the use_single_nic semaphore even when dual NIC is enabled" do
        create_management_subnet
        Strand.create_with_id(gcp_resource, prog: "Postgres::PostgresResourceNexus", label: "wait")
        allow(Config).to receive(:gcp_postgres_dual_nic).and_return(true)
        gcp_resource.project.set_ff_postgres_gcp_dual_nic(true)
        gcp_resource.incr_use_dual_nic
        expect(gcp_resource.reload.use_separate_management_nic?).to be true

        gcp_resource.incr_use_single_nic
        expect(gcp_resource.reload.use_separate_management_nic?).to be false
      end

      it "is false while the management subnet is missing or not ready" do
        project.set_ff_postgres_gcp_dual_nic(true)
        expect(gcp_resource.use_separate_management_nic?).to be false

        create_management_subnet(label: "create_subnet")
        expect(gcp_resource.use_separate_management_nic?).to be false
      end

      it "stays true once a server has a management NIC, also with the flag off" do
        mgmt_subnet = create_management_subnet
        vm = create_gcp_server("pg-gcp-vm1")
        expect(gcp_resource.use_separate_management_nic?).to be false

        add_management_nic(vm, mgmt_subnet)
        mgmt_subnet.strand.update(label: "update_firewall_rules")
        expect(gcp_resource.use_separate_management_nic?).to be true
      end
    end

    describe "#ensure_management_subnet" do
      it "creates the management subnet of the location once, only under the flag" do
        gcp_resource.ensure_management_subnet
        expect(PrivateSubnet.gcp_management_subnet(gcp_location)).to be_nil

        gcp_resource.project.set_ff_postgres_gcp_dual_nic(true)
        gcp_resource.ensure_management_subnet
        mgmt_subnet = PrivateSubnet.gcp_management_subnet(gcp_location)
        expect(mgmt_subnet.strand.prog).to eq("Vnet::Gcp::SubnetNexus")
        expect(mgmt_subnet.strand.label).to eq("start")

        gcp_resource.ensure_management_subnet
        expect(PrivateSubnet.where(name: PrivateSubnet::GCP_MANAGEMENT_SUBNET_NAME).select_map(:id)).to eq([mgmt_subnet.id])
      end

      it "creates the management subnet of the location under the use_dual_nic semaphore" do
        Strand.create_with_id(gcp_resource, prog: "Postgres::PostgresResourceNexus", label: "wait")
        gcp_resource.incr_use_dual_nic
        gcp_resource.ensure_management_subnet
        expect(PrivateSubnet.gcp_management_subnet(gcp_location).strand.label).to eq("start")
      end

      it "does not create the management subnet under the use_single_nic semaphore" do
        Strand.create_with_id(gcp_resource, prog: "Postgres::PostgresResourceNexus", label: "wait")
        gcp_resource.project.set_ff_postgres_gcp_dual_nic(true)
        gcp_resource.incr_use_single_nic
        gcp_resource.ensure_management_subnet
        expect(PrivateSubnet.gcp_management_subnet(gcp_location)).to be_nil
      end
    end

    describe "#mgmt_ssh_via_user_security_group?" do
      let(:ssh_rules) { gcp_resource.internal_firewall_rules.select { it[:port_range].to_range.cover?(22) } }

      before do
        allow(Config).to receive(:control_plane_outbound_cidrs).and_return(["1.2.3.4/32"])
        gcp_subnet = PrivateSubnet.create(name: "pg-gcp-subnet", project_id: project.id, location_id: gcp_location.id,
          net4: "172.0.4.0/26", net6: "fdfa:b5aa:14a3:4a41::/64")
        gcp_resource.update(private_subnet_id: gcp_subnet.id)
        create_management_subnet
      end

      it "keeps port 22 in the internal firewall of a single-NIC resource" do
        expect(gcp_resource.mgmt_ssh_via_user_security_group?).to be true
        expect(ssh_rules.map { it[:cidr] }).to eq(["1.2.3.4/32"])
      end

      it "leaves port 22 out of the internal firewall of a new dual-NIC resource" do
        gcp_resource.project.set_ff_postgres_gcp_dual_nic(true)
        expect(gcp_resource.mgmt_ssh_via_user_security_group?).to be false
        expect(ssh_rules).to be_empty
      end

      it "keeps port 22 while a server of a dual-NIC resource has no management NIC" do
        add_management_nic(create_gcp_server("pg-gcp-vm1"), PrivateSubnet.gcp_management_subnet(gcp_location))
        expect(gcp_resource.mgmt_ssh_via_user_security_group?).to be false

        create_gcp_server("pg-gcp-vm2")
        expect(gcp_resource.reload.mgmt_ssh_via_user_security_group?).to be true
      end
    end

    describe "#remove_unneeded_internal_ssh_rules" do
      let(:firewall) { Firewall.create(name: "#{gcp_resource.ubid}-internal-firewall", location: gcp_location, project: service_project) }
      let(:mgmt_subnet) { create_management_subnet }
      let(:gcp_subnet) {
        PrivateSubnet.create(name: "pg-gcp-subnet", project_id: project.id, location_id: gcp_location.id,
          net4: "172.0.4.0/26", net6: "fdfa:b5aa:14a3:4a41::/64")
      }
      let(:gcp_vpc) {
        vpc = GcpVpc.create(project_id: project.id, location_id: gcp_location.id, name: "ubicloud-vpc")
        Strand.create_with_id(vpc, prog: "Vnet::Gcp::VpcNexus", label: "wait")
        DB[:private_subnet_gcp_vpc].insert(private_subnet_id: gcp_subnet.id, gcp_vpc_id: vpc.id)
        vpc
      }
      let(:ssh_cidrs) { firewall.reload.firewall_rules.select { it.port_range.to_range.cover?(22) }.map { it.cidr.to_s } }
      let(:update_semaphores) { Semaphore.where(name: "update_firewall_rules") }

      def create_attached_server(name, with_mgmt_nic:)
        vm = create_gcp_server(name, private_subnet_id: gcp_subnet.id)
        add_management_nic(vm, mgmt_subnet) if with_mgmt_nic
        vm.add_vm_firewall(firewall)
        vm
      end

      before do
        allow(Config).to receive(:control_plane_outbound_cidrs).and_return(["1.2.3.4/32"])
        gcp_vpc
        gcp_resource.update(private_subnet_id: gcp_subnet.id)
        firewall.replace_firewall_rules(gcp_resource.internal_firewall_rules)
      end

      it "keeps port 22 while a server has no management NIC" do
        create_attached_server("pg-gcp-vm1", with_mgmt_nic: true)
        create_attached_server("pg-gcp-vm2", with_mgmt_nic: false)
        update_semaphores.delete

        gcp_resource.remove_unneeded_internal_ssh_rules
        expect(ssh_cidrs).to eq(["1.2.3.4/32"])
        expect(update_semaphores.count).to eq(0)
      end

      it "removes port 22 and updates the VPC and the VMs once every server has a management NIC" do
        vm = create_attached_server("pg-gcp-vm1", with_mgmt_nic: true)
        update_semaphores.delete

        gcp_resource.remove_unneeded_internal_ssh_rules
        expect(ssh_cidrs).to be_empty
        expect(firewall.firewall_rules.map { it.port_range.begin }.uniq.sort).to eq([5432, 6432])
        expect(update_semaphores.select_map(:strand_id)).to contain_exactly(vm.id, gcp_vpc.id)

        gcp_resource.remove_unneeded_internal_ssh_rules
        expect(update_semaphores.count).to eq(2)
      end
    end

    describe "#management_nic_use_eip?" do
      it "is false with the IPv6 SSH flag" do
        expect(gcp_resource.management_nic_use_eip?).to be true
        gcp_resource.project.set_ff_postgres_gcp_ssh_ipv6(true)
        expect(gcp_resource.management_nic_use_eip?).to be false
      end
    end
  end

  it "client_ca_certificates is nil while either client_root_cert_1 or client_root_cert_2 also nil" do
    postgres_resource.update(client_root_cert_1: "1", client_root_cert_2: "2")
    expect(postgres_resource.client_ca_certificates).not_to be_nil
    postgres_resource.update(client_root_cert_1: nil, client_root_cert_2: "2")
    expect(postgres_resource.client_ca_certificates).to be_nil
    postgres_resource.update(client_root_cert_1: "1", client_root_cert_2: nil)
    expect(postgres_resource.client_ca_certificates).to be_nil
  end

  describe "#signing_key and #client_signing_key" do
    def set_roots(root_1_days)
      (r1, k1), (r2, k2) = [root_1_days, 365 * 10].map { Util.create_root_certificate(common_name: "test CA", duration: 60 * 60 * 24 * it) }
      postgres_resource.update(root_cert_1: r1, root_cert_key_1: k1, root_cert_2: r2, root_cert_key_2: k2,
        client_root_cert_1: r1, client_root_cert_key_1: k1, client_root_cert_2: r2, client_root_cert_key_2: k2)
      [r1, r2]
    end

    it "signs server certificates with root_cert_1 until it has a year left" do
      r1, _ = set_roots(366)
      expect(postgres_resource.signing_key.first.to_pem).to eq r1
      _, r2 = set_roots(364)
      expect(postgres_resource.signing_key.first.to_pem).to eq r2
    end

    it "signs client certificates with client_root_cert_1 until it has 366 days plus 6 months left" do
      r1, _ = set_roots(547)
      expect(postgres_resource.client_signing_key.first.to_pem).to eq r1
      r1, r2 = set_roots(545)
      expect(postgres_resource.client_signing_key.first.to_pem).to eq r2
      expect(postgres_resource.signing_key.first.to_pem).to eq r1
    end
  end

  describe "#update_target_sizes_with_replicas" do
    let(:replica) {
      described_class.create(
        name: "pg-replica", superuser_password: "dummy-password", ha_type: "none",
        target_version: "17", location_id:, project_id: project.id, user_config: {},
        pgbouncer_user_config: {}, target_vm_size: "standard-2", target_storage_size_gib: 64,
        parent_id: postgres_resource.id,
      )
    }

    before { allow(postgres_resource).to receive(:read_replicas).and_return([replica]) }

    it "updates self and each read replica" do
      postgres_resource.update_target_sizes_with_replicas(target_vm_size: "standard-8", target_storage_size_gib: 256, ha_type: "async")

      expect(postgres_resource.reload).to have_attributes(target_vm_size: "standard-8", target_storage_size_gib: 256, ha_type: "async")
      expect(replica.reload).to have_attributes(target_vm_size: "standard-8", target_storage_size_gib: 256)
    end

    it "clears ignore_instance_size_mismatch on all servers when target_vm_size changes" do
      parent_server = instance_double(PostgresServer)
      replica_server = instance_double(PostgresServer)
      allow(postgres_resource).to receive(:servers).and_return([parent_server])
      allow(replica).to receive(:servers).and_return([replica_server])

      expect(parent_server).to receive(:decr_ignore_instance_size_mismatch)
      expect(replica_server).to receive(:decr_ignore_instance_size_mismatch)

      postgres_resource.update_target_sizes_with_replicas(target_vm_size: "standard-8", target_storage_size_gib: 256)
    end

    it "does not clear ignore_instance_size_mismatch when target_vm_size does not change" do
      parent_server = instance_double(PostgresServer)
      allow(postgres_resource).to receive(:servers).and_return([parent_server])

      expect(parent_server).not_to receive(:decr_ignore_instance_size_mismatch)

      postgres_resource.update_target_sizes_with_replicas(target_vm_size: postgres_resource.target_vm_size, target_storage_size_gib: 256)
    end

    it "clamps ubicloud.shared_memory_percent on self and replicas when scaling down" do
      # standard-8 is 32 GiB, so 75 is allowed; standard-4 is 16 GiB, where the
      # ceiling drops to 50.
      postgres_resource.update(target_vm_size: "standard-8", user_config: {"ubicloud.shared_memory_percent" => "75", "work_mem" => "32MB"})
      replica.update(user_config: {"ubicloud.shared_memory_percent" => "60"})

      postgres_resource.update_target_sizes_with_replicas(target_vm_size: "standard-4", target_storage_size_gib: 256)

      expect(postgres_resource.reload.user_config).to eq({"ubicloud.shared_memory_percent" => "50", "work_mem" => "32MB"})
      expect(replica.reload.user_config).to eq({"ubicloud.shared_memory_percent" => "50"})
    end

    it "leaves ubicloud.shared_memory_percent alone when the new size still allows it" do
      postgres_resource.update(user_config: {"ubicloud.shared_memory_percent" => "50"})

      postgres_resource.update_target_sizes_with_replicas(target_vm_size: "standard-8", target_storage_size_gib: 256)

      expect(postgres_resource.reload.user_config).to eq({"ubicloud.shared_memory_percent" => "50"})
    end

    it "leaves a config without ubicloud.shared_memory_percent untouched" do
      postgres_resource.update(user_config: {"work_mem" => "32MB"})

      postgres_resource.update_target_sizes_with_replicas(target_vm_size: "standard-8", target_storage_size_gib: 256)

      expect(postgres_resource.reload.user_config).to eq({"work_mem" => "32MB"})
    end
  end

  describe "#provision_new_standby" do
    before do
      allow(Config).to receive(:postgres_service_project_id).and_return(project.id)
    end

    let(:vm1) { create_hosted_vm(project, private_subnet, "pg-vm-1") }
    let(:vm2) { create_hosted_vm(project, private_subnet, "pg-vm-2") }
    let(:ps1) {
      PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm1.id, is_representative: true,
        synchronization_status: "ready", timeline_access: "push", version: postgres_resource.target_version)
    }
    let(:ps2) {
      PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm2.id,
        synchronization_status: "ready", timeline_access: "fetch", version: postgres_resource.target_version)
    }

    it "provisions a new server without excluding hosts when Config.allow_unspread_servers is true for regular instances" do
      allow(Config).to receive(:allow_unspread_servers).and_return(true)
      ps1
      expect(Prog::Postgres::PostgresServerNexus).to receive(:assemble).with(hash_including(exclude_data_centers: [])).and_call_original

      postgres_resource.provision_new_standby
      expect(PostgresServer.count).to eq(2)
      new_server = PostgresServer.exclude(id: ps1.id).first
      expect(new_server).not_to be_nil
      expect(new_server.resource_id).to eq(postgres_resource.id)
      expect(new_server.timeline_access).to eq("fetch")
      expect(new_server.vm.vm_firewalls).to eq([postgres_resource.internal_firewall])
      expect(new_server.vm.strand.stack[0]["exclude_data_centers"]).to eq([])
    end

    it "reuses the existing timeline rather than creating a new one (HA reprovision keeps a single timeline)" do
      allow(Config).to receive(:allow_unspread_servers).and_return(true)
      ps1

      expect { postgres_resource.provision_new_standby }.not_to change(PostgresTimeline, :count)
      new_server = PostgresServer.exclude(id: ps1.id).first
      expect(new_server.timeline_id).to eq(timeline.id)
      expect(new_server.timeline_access).to eq("fetch")
    end

    describe "excludes only active server data centers" do
      before do
        allow(Config).to receive(:allow_unspread_servers).and_return(false)
        ps1
        ps2
        vm_host_1 = create_vm_host
        vm_host_1.update(data_center: "dc1")
        vm_host_2 = create_vm_host
        vm_host_2.update(data_center: "dc2")
        vm1.update(vm_host_id: vm_host_1.id)
        VmStorageVolume.create(vm_id: vm1.id, size_gib: postgres_resource.target_storage_size_gib, boot: false, disk_index: 0)
        vm2.update(vm_host_id: vm_host_2.id)
        VmStorageVolume.create(vm_id: vm2.id, size_gib: postgres_resource.target_storage_size_gib, boot: false, disk_index: 0)
        allow(postgres_resource).to receive(:servers).and_return([ps1, ps2])
      end

      it "excludes both data centers when both servers are active" do
        expect(Prog::Postgres::PostgresServerNexus).to receive(:assemble).with(hash_including(exclude_data_centers: contain_exactly("dc1", "dc2"))).and_call_original
        postgres_resource.provision_new_standby
      end

      it "does not exclude data center of a server being recycled" do
        Strand.create_with_id(ps2, prog: "Postgres::PostgresServerNexus", label: "wait")
        ps2.incr_recycle
        expect(Prog::Postgres::PostgresServerNexus).to receive(:assemble).with(hash_including(exclude_data_centers: ["dc1"])).and_call_original
        postgres_resource.provision_new_standby
      end

      it "does not exclude data center of a server being destroyed" do
        Strand.create_with_id(ps2, prog: "Postgres::PostgresServerNexus", label: "wait")
        ps2.incr_destroy
        expect(Prog::Postgres::PostgresServerNexus).to receive(:assemble).with(hash_including(exclude_data_centers: ["dc1"])).and_call_original
        postgres_resource.provision_new_standby
      end
    end

    describe "with servers placed by the allocator" do
      before do
        allow(Config).to receive(:allow_unspread_servers).and_return(false)
        ps1
        VmStorageVolume.create(vm_id: vm1.id, size_gib: postgres_resource.target_storage_size_gib, boot: false, disk_index: 0)
      end

      def create_postgres_host(index, data_center: nil)
        vm_host = create_vm_host(data_center:, total_cpus: 96, total_sockets: 1)
        BootImage.create(vm_host_id: vm_host.id, name: postgres_resource.boot_image("17", "x64", postgres_resource.target_image_family), version: "20260824.1.0", activated_at: Time.now, size_gib: 10)
        StorageDevice.create(vm_host_id: vm_host.id, name: "DEFAULT", available_storage_gib: 1000, total_storage_gib: 1000)
        VhostBlockBackend.create(vm_host_id: vm_host.id, version: "v0.4.0", allocation_weight: 100)
        Address.create(cidr: "10.0.#{index}.0/30", routed_to_host_id: vm_host.id).populate_ipv4_addresses
        vm_host
      end

      def place_new_standby
        vm = postgres_resource.reload.provision_new_standby.subject.vm
        expect { Prog::Vm::Metal::Nexus.new(vm.strand).start }.to hop("create_unix_user", "Vm::Metal::Nexus")
        vm.reload.vm_host_id
      end

      it "places each standby on an unused host if no host has a data center" do
        hosts = Array.new(3) { create_postgres_host(it) }
        vm1.update(vm_host_id: hosts[0].id)

        standby_host_ids = [place_new_standby, place_new_standby]
        expect(standby_host_ids).to match_array(hosts[1..].map(&:id))
      end

      it "places each standby on an unused host if all hosts are in the same data center" do
        hosts = Array.new(3) { create_postgres_host(it, data_center: "dc1") }
        vm1.update(vm_host_id: hosts[0].id)

        standby_host_ids = [place_new_standby, place_new_standby]
        expect(standby_host_ids).to match_array(hosts[1..].map(&:id))
      end

      it "reuses the host of a server being recycled if there is a single data center" do
        hosts = Array.new(2) { create_postgres_host(it) }
        vm1.update(vm_host_id: hosts[0].id)
        expect(place_new_standby).to eq(hosts[1].id)
        PostgresServer.first(is_representative: false).incr_recycle

        expect(place_new_standby).to eq(hosts[1].id)
      end

      it "does not reuse the host of an unavailable server if there is a single data center" do
        hosts = Array.new(2) { create_postgres_host(it) }
        vm1.update(vm_host_id: hosts[0].id)
        expect(place_new_standby).to eq(hosts[1].id)
        PostgresServer.first(is_representative: false).incr_recycle_unavailable_server

        # Make the allocator prefer the host of the unavailable server.
        free_host = create_postgres_host(2)
        free_host.update(score_offset: 10)
        expect(place_new_standby).to eq(free_host.id)
      end

      it "does not reuse the host of an unavailable server that is being destroyed" do
        hosts = Array.new(2) { create_postgres_host(it) }
        vm1.update(vm_host_id: hosts[0].id)
        expect(place_new_standby).to eq(hosts[1].id)
        standby = PostgresServer.first(is_representative: false)
        standby.incr_recycle_unavailable_server
        standby.incr_destroy

        free_host = create_postgres_host(2)
        free_host.update(score_offset: 10)
        expect(place_new_standby).to eq(free_host.id)
      end

      it "does not reuse the host of an unavailable server with no data center if there are multiple data centers" do
        hosts = Array.new(2) { create_postgres_host(it) }
        vm1.update(vm_host_id: hosts[0].id)
        expect(place_new_standby).to eq(hosts[1].id)
        PostgresServer.first(is_representative: false).incr_recycle_unavailable_server

        free_hosts = ["dc1", "dc2"].each_with_index.map { |data_center, index| create_postgres_host(index + 2, data_center:) }
        free_hosts.each { it.update(score_offset: 10) }
        expect(free_hosts.map(&:id)).to include(place_new_standby)
      end

      it "places the standby in another data center if there are multiple" do
        hosts = ["dc1", "dc1", "dc2"].each_with_index.map { |data_center, index| create_postgres_host(index, data_center:) }
        vm1.update(vm_host_id: hosts[0].id)

        expect(place_new_standby).to eq(hosts[2].id)
      end

      it "excludes the host of a server with no data center if there are multiple data centers" do
        host = create_postgres_host(0)
        other_hosts = ["dc1", "dc2"].each_with_index.map { |data_center, index| create_postgres_host(index + 1, data_center:) }
        vm1.update(vm_host_id: host.id)

        standby_host_ids = [place_new_standby, place_new_standby]
        expect(standby_host_ids).to match_array(other_hosts.map(&:id))
      end
    end

    describe "use_different_az excludes only active server AZs" do
      before do
        expect(postgres_resource.location).to receive(:provider).and_return(HostProvider::AWS_PROVIDER_NAME).at_least(:once)
        ps1
        ps2
        NicAwsResource.create_with_id(vm1.user_nic.id, subnet_az: "a")
        NicAwsResource.create_with_id(vm2.user_nic.id, subnet_az: "b")
        allow(ps1).to receive_messages(needs_recycling?: false, destroy_set?: false)
        allow(ps2).to receive_messages(needs_recycling?: false, destroy_set?: false)
        allow(postgres_resource).to receive_messages(servers: [ps1, ps2], use_different_az_set?: true)
      end

      it "excludes both AZs when both servers are active" do
        expect(Prog::Postgres::PostgresServerNexus).to receive(:assemble).with(hash_including(exclude_availability_zones: contain_exactly("a", "b"))).and_call_original
        postgres_resource.provision_new_standby
        new_server = PostgresServer.exclude(id: [ps1.id, ps2.id]).first
        expect(new_server.vm.strand.stack[0]["unsupported_azs"]).to contain_exactly("a", "b")
        expect(new_server.vm.strand.stack[0]["exclude_availability_zones"]).to eq([])
      end

      it "does not exclude AZ of a server being recycled" do
        allow(ps2).to receive(:needs_recycling?).and_return(true)
        expect(Prog::Postgres::PostgresServerNexus).to receive(:assemble).with(hash_including(exclude_availability_zones: ["a"])).and_call_original
        postgres_resource.provision_new_standby
      end

      it "does not exclude AZ of a server being destroyed" do
        allow(ps2).to receive(:destroy_set?).and_return(true)
        expect(Prog::Postgres::PostgresServerNexus).to receive(:assemble).with(hash_including(exclude_availability_zones: ["a"])).and_call_original
        postgres_resource.provision_new_standby
      end
    end

    describe "with a requested availability zone" do
      before do
        expect(postgres_resource.location).to receive(:provider).and_return(HostProvider::AWS_PROVIDER_NAME).at_least(:once)
        ps1
        ps2
        NicAwsResource.create_with_id(vm1.user_nic.id, subnet_az: "a")
        NicAwsResource.create_with_id(vm2.user_nic.id, subnet_az: "b")
        LocationAz.create(location_id:, az: "a", zone_id: "usw2-az1")
        LocationAz.create(location_id:, az: "b", zone_id: "usw2-az2")
        LocationAz.create(location_id:, az: "c", zone_id: "usw2-az3")
        VmStorageVolume.create(vm_id: vm1.id, size_gib: postgres_resource.target_storage_size_gib, boot: false, disk_index: 0)
        VmStorageVolume.create(vm_id: vm2.id, size_gib: postgres_resource.target_storage_size_gib, boot: false, disk_index: 0)
        postgres_resource.incr_use_different_az
      end

      it "pins new servers to the zone the required id names, spread or not" do
        postgres_resource.update(required_availability_zone_id: "usw2-az1")
        expect(Prog::Postgres::PostgresServerNexus).to receive(:assemble)
          .with(hash_including(availability_zone: "a", availability_zone_required: true, exclude_availability_zones: [])).and_call_original
        postgres_resource.provision_new_standby
        new_server = PostgresServer.exclude(id: [ps1.id, ps2.id]).first
        expect(new_server.vm.strand.stack[0]["required_availability_zone"]).to eq("a")
      end

      it "prefers the zone the preferred id names while still excluding the azs in use" do
        postgres_resource.update(preferred_availability_zone_id: "usw2-az3")
        expect(Prog::Postgres::PostgresServerNexus).to receive(:assemble)
          .with(hash_including(availability_zone: "c", availability_zone_required: false, exclude_availability_zones: contain_exactly("a", "b"))).and_call_original
        postgres_resource.provision_new_standby
        new_server = PostgresServer.exclude(id: [ps1.id, ps2.id]).first
        expect(new_server.vm.strand.stack[0]["required_availability_zone"]).to be_nil
      end

      it "drops the preferred zone when a server already occupies it" do
        postgres_resource.update(preferred_availability_zone_id: "usw2-az2")
        expect(Prog::Postgres::PostgresServerNexus).to receive(:assemble)
          .with(hash_including(availability_zone: nil, exclude_availability_zones: contain_exactly("a", "b"))).and_call_original
        postgres_resource.provision_new_standby
      end

      it "ignores a preferred zone id the location does not have" do
        postgres_resource.update(preferred_availability_zone_id: "usw2-az9")
        expect(Prog::Postgres::PostgresServerNexus).to receive(:assemble)
          .with(hash_including(availability_zone: nil)).and_call_original
        postgres_resource.provision_new_standby
      end

      it "refuses to place a server when the location does not have the required zone id" do
        postgres_resource.update(required_availability_zone_id: "usw2-az9")
        expect {
          postgres_resource.provision_new_standby
        }.to raise_error RuntimeError, "#{postgres_resource.location.name} has no availability zone usw2-az9"
      end
    end

    it "provisions a new server in a used az for aws if use_different_az_set? is false" do
      expect(postgres_resource.location).to receive(:provider).and_return(HostProvider::AWS_PROVIDER_NAME).at_least(:once)
      ps1
      ps2
      NicAwsResource.create_with_id(vm1.user_nic.id, subnet_az: "a")
      NicAwsResource.create_with_id(vm2.user_nic.id, subnet_az: "b")

      expect(postgres_resource).to receive(:representative_server).and_return(ps1)
      expect(Prog::Postgres::PostgresServerNexus).to receive(:assemble).with(hash_including(availability_zone: "a")).and_call_original
      expect(postgres_resource).to receive(:use_different_az_set?).and_return(false)

      postgres_resource.provision_new_standby
      expect(postgres_resource.reload.servers.count).to eq(3)
      new_server = PostgresServer.exclude(id: [ps1.id, ps2.id]).first
      expect(new_server.vm.user_nic.strand.stack[0]["availability_zone"]).to eq("a")
    end

    it "aims a new server at the preferred az rather than following the representative server" do
      expect(postgres_resource.location).to receive(:provider).and_return(HostProvider::AWS_PROVIDER_NAME).at_least(:once)
      ps1
      NicAwsResource.create_with_id(vm1.user_nic.id, subnet_az: "a")
      LocationAz.create(location_id:, az: "c", zone_id: "usw2-az3")
      postgres_resource.update(preferred_availability_zone_id: "usw2-az3")

      expect(Prog::Postgres::PostgresServerNexus).to receive(:assemble)
        .with(hash_including(availability_zone: "c", exclude_availability_zones: [])).and_call_original
      postgres_resource.provision_new_standby
      new_server = PostgresServer.exclude(id: ps1.id).first
      expect(new_server.vm.user_nic.strand.stack[0]["availability_zone"]).to eq("c")
    end

    it "provisions a new server with the correct timeline for a regular instance" do
      ps1
      allow(Config).to receive(:allow_unspread_servers).and_return(true)
      allow(postgres_resource).to receive_messages(read_replica?: false, timeline:)
      expect(postgres_resource.location).to receive(:provider).and_return(HostProvider::HETZNER_PROVIDER_NAME).at_least(:once)

      expect(Prog::Postgres::PostgresServerNexus).to receive(:assemble).with(hash_including(timeline_id: timeline.id)).and_call_original

      new_server = postgres_resource.provision_new_standby.subject
      expect(new_server).not_to be_nil
      expect(new_server.timeline_id).to eq(timeline.id)
      expect(new_server.vm.strand.stack[0]["exclude_host_ids"]).to eq([])
    end

    it "provisions a new server with the correct timeline for a read replica" do
      ps1
      allow(Config).to receive(:allow_unspread_servers).and_return(true)
      parent_timeline = create_postgres_timeline(location_id:)
      parent_resource = instance_double(described_class, timeline: parent_timeline)
      allow(postgres_resource).to receive_messages(read_replica?: true, parent: parent_resource)
      expect(postgres_resource.location).to receive(:provider).and_return(HostProvider::HETZNER_PROVIDER_NAME).at_least(:once)

      expect(Prog::Postgres::PostgresServerNexus).to receive(:assemble).with(hash_including(timeline_id: parent_timeline.id)).and_call_original

      expect { postgres_resource.provision_new_standby }.to change(PostgresServer, :count).by(1)
      new_server = PostgresServer.exclude(id: ps1.id).order(:created_at).last
      expect(new_server.timeline_id).to eq(parent_timeline.id)
      expect(new_server.vm.strand.stack[0]["exclude_host_ids"]).to eq([])
    end

    it "provisions a new server excluding the representative server's host for leaseweb" do
      allow(Config).to receive(:allow_unspread_servers).and_return(false)
      expect(postgres_resource.location).to receive(:provider).and_return(HostProvider::LEASEWEB_PROVIDER_NAME).at_least(:once)
      ps1
      vm_host = create_vm_host
      vm1.update(vm_host_id: vm_host.id)

      expect(Prog::Postgres::PostgresServerNexus).to receive(:assemble).with(hash_including(exclude_host_ids: [vm_host.id])).and_call_original

      postgres_resource.provision_new_standby
      expect(postgres_resource.reload.servers.count).to eq(2)
      new_server = PostgresServer.exclude(id: ps1.id).first
      expect(new_server.vm.strand.stack[0]["exclude_host_ids"]).to eq([vm_host.id])
    end
  end

  it "returns has_enough_fresh_servers correctly" do
    # Create a server that doesn't need recycling (matches target_vm_size, target_storage_size_gib, target_version)
    vm = create_hosted_vm(project, private_subnet, "pg-vm-fresh")
    vm_host = create_vm_host
    storage_device = StorageDevice.create(name: "nvme0", vm_host_id: vm_host.id, total_storage_gib: 100, available_storage_gib: 80)
    VmStorageVolume.create(vm_id: vm.id, boot: false, size_gib: 64, disk_index: 1, storage_device_id: storage_device.id)
    PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm.id,
      is_representative: true, synchronization_status: "ready", timeline_access: "push", version: "17")

    postgres_resource.update(ha_type: PostgresResource::HaType::NONE)
    expect(postgres_resource.has_enough_fresh_servers?).to be(true)
    postgres_resource.update(ha_type: PostgresResource::HaType::ASYNC)
    expect(postgres_resource.has_enough_fresh_servers?).to be(false)
  end

  it "returns has_enough_fresh_servers correctly during upgrades" do
    # Create representative server with version 16 so version returns "16"
    vm_rep = create_hosted_vm(project, private_subnet, "pg-vm-rep")
    PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm_rep.id,
      is_representative: true, synchronization_status: "ready", timeline_access: "push", version: "16")

    # Set target_version to trigger upgrade path (version < target_version)
    postgres_resource.update(target_version: "17")

    # Create candidate server
    vm = create_hosted_vm(project, private_subnet, "pg-vm-fresh")
    candidate_server = PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm.id,
      synchronization_status: "ready", timeline_access: "push", version: "17")

    # Stub consecutive returns: first candidate exists, then nil (tests both branches)
    expect(postgres_resource).to receive(:upgrade_candidate_server).and_return(candidate_server, nil)
    expect(postgres_resource.has_enough_fresh_servers?).to be(true)
    expect(postgres_resource.has_enough_fresh_servers?).to be(false)
  end

  describe "family image migration" do
    def create_family_server(name:, image_family:, is_representative:, ready: true)
      vm = create_hosted_vm(project, private_subnet, name)
      server = PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm.id,
        is_representative:, synchronization_status: "ready",
        timeline_access: is_representative ? "push" : "fetch", version: "17", image_family:)
      Strand.create_with_id(server, prog: "Postgres::PostgresServerNexus", label: ready ? "wait" : "start")
      server
    end

    it "#family_migration_in_progress? is true while the representative runs a different family" do
      create_family_server(name: "pg-rep", image_family: "ubuntu-2204", is_representative: true)
      postgres_resource.update(target_image_family: "ubuntu-2604")
      expect(postgres_resource.reload.family_migration_in_progress?).to be(true)
    end

    it "#family_migration_in_progress? is false once the representative runs the target family" do
      create_family_server(name: "pg-rep", image_family: "ubuntu-2604", is_representative: true)
      postgres_resource.update(target_image_family: "ubuntu-2604")
      expect(postgres_resource.reload.family_migration_in_progress?).to be(false)
    end

    it "#family_migration_in_progress? is false for a read replica" do
      create_family_server(name: "pg-rep", image_family: "ubuntu-2204", is_representative: true)
      parent = create_postgres_resource(project:, location_id:)
      postgres_resource.update(parent_id: parent.id, target_image_family: "ubuntu-2604")
      expect(postgres_resource.reload.family_migration_in_progress?).to be(false)
    end

    it "#family_migration_candidate returns the newest target-family standby" do
      create_family_server(name: "pg-rep", image_family: "ubuntu-2204", is_representative: true)
      postgres_resource.update(target_image_family: "ubuntu-2604")
      candidate = create_family_server(name: "pg-cand", image_family: "ubuntu-2604", is_representative: false)
      expect(postgres_resource.reload.family_migration_candidate).to eq(candidate)
    end

    it "gates convergence on a single fresh, ready candidate during the migration" do
      create_family_server(name: "pg-rep", image_family: "ubuntu-2204", is_representative: true)
      postgres_resource.update(target_image_family: "ubuntu-2604")
      expect(postgres_resource.reload.has_enough_fresh_servers?).to be(false)
      expect(postgres_resource.has_enough_ready_servers?).to be(false)

      create_family_server(name: "pg-cand", image_family: "ubuntu-2604", is_representative: false)
      expect(postgres_resource.reload.has_enough_fresh_servers?).to be(true)
      expect(postgres_resource.has_enough_ready_servers?).to be(true)
    end
  end

  describe "#upgrade_candidate_server" do
    let(:vm_host) { create_vm_host }
    let(:storage_device) {
      StorageDevice.create(
        name: "nvme0", vm_host_id: vm_host.id,
        total_storage_gib: 100, available_storage_gib: 80,
      )
    }

    def create_server_with_boot_image(boot_image_version:, is_representative: false, created_offset: 0, image_family: "ubuntu-2204")
      vm = create_hosted_vm(project, private_subnet, "pg-vm-#{SecureRandom.hex(4)}")
      boot_image = BootImage.create(
        name: "postgres-ubuntu-#{SecureRandom.hex(4)}", version: boot_image_version,
        vm_host_id: vm_host.id, activated_at: Time.now, size_gib: 10,
      )
      VmStorageVolume.create(
        vm_id: vm.id, boot: true, size_gib: 64, disk_index: 0,
        storage_device_id: storage_device.id, boot_image_id: boot_image.id,
      )
      PostgresServer.create(
        timeline:, resource_id: postgres_resource.id, vm_id: vm.id,
        is_representative:, image_family:,
        created_at: Time.now + created_offset,
        synchronization_status: "ready", timeline_access: "push", version: "17",
      )
    end

    it "returns candidate when available and location is not aws" do
      # Primary server
      create_server_with_boot_image(boot_image_version: "20240801", is_representative: true)
      # Standby servers with valid boot image
      create_server_with_boot_image(boot_image_version: "20240801", created_offset: -3600)
      standby2 = create_server_with_boot_image(boot_image_version: "20240801", created_offset: 0)

      # Should return the standby with latest created_at
      expect(postgres_resource.upgrade_candidate_server).to eq(standby2)
    end

    it "skips a standby that is not on the target image family, as it would still need recycling after the upgrade" do
      create_server_with_boot_image(boot_image_version: "20240801", is_representative: true)
      create_server_with_boot_image(boot_image_version: "20240801", created_offset: 0)
      postgres_resource.update(target_image_family: "ubuntu-2604")
      expect(postgres_resource.reload.upgrade_candidate_server).to be_nil

      new_family = create_server_with_boot_image(boot_image_version: "20260824.1.0", created_offset: -3600, image_family: "ubuntu-2604")
      expect(postgres_resource.reload.upgrade_candidate_server).to eq(new_family)
    end

    it "returns nil when candidate is not available and location is not aws" do
      # Primary server
      create_server_with_boot_image(boot_image_version: "20240801", is_representative: true)
      # Standby servers with old boot image (< 20240801)
      create_server_with_boot_image(boot_image_version: "20240729", created_offset: -3600)
      create_server_with_boot_image(boot_image_version: "20240729", created_offset: 0)

      expect(postgres_resource.upgrade_candidate_server).to be_nil
    end

    it "returns candidate when available and location is aws" do
      # Create AWS location
      aws_location = Location.create(
        name: "us-west-2", provider: "aws", display_name: "aws-us-west-2",
        ui_name: "AWS US West 2", visible: true,
      )
      aws_subnet = PrivateSubnet.create(
        name: "aws-subnet", project_id: project.id, location_id: aws_location.id,
        net4: "172.0.1.0/26", net6: "fdfa:b5aa:14a3:4a3e::/64",
      )
      aws_timeline = create_postgres_timeline(location_id: aws_location.id)
      aws_resource = described_class.create(
        name: "pg-aws", superuser_password: "dummy-password", ha_type: "none",
        target_version: "17", location_id: aws_location.id, project_id: project.id,
        user_config: {}, pgbouncer_user_config: {}, target_vm_size: "standard-2",
        target_storage_size_gib: 64,
      )

      # Create VMs with AWS boot images
      vm1 = Prog::Vm::Nexus.assemble_with_sshable(
        project.id, name: "aws-vm-1", private_subnet_id: aws_subnet.id,
        location_id: aws_location.id, unix_user: "ubi", boot_image: "ami-12345678",
      ).subject

      vm2 = Prog::Vm::Nexus.assemble_with_sshable(
        project.id, name: "aws-vm-2", private_subnet_id: aws_subnet.id,
        location_id: aws_location.id, unix_user: "ubi", boot_image: "ami-87654321",
      ).subject

      vm3 = Prog::Vm::Nexus.assemble_with_sshable(
        project.id, name: "aws-vm-3", private_subnet_id: aws_subnet.id,
        location_id: aws_location.id, unix_user: "ubi", boot_image: "ami-primary",
      ).subject

      # Create PgAwsAmi for the first AMI only
      PgAwsAmi.create(aws_ami_id: "ami-12345678", arch: "x64")

      # Primary
      PostgresServer.create(
        timeline: aws_timeline, resource_id: aws_resource.id, vm_id: vm3.id,
        is_representative: true, synchronization_status: "ready",
        timeline_access: "push", version: "17",
      )
      # Standby with valid AMI (older)
      standby1 = PostgresServer.create(
        timeline: aws_timeline, resource_id: aws_resource.id, vm_id: vm1.id,
        is_representative: false, created_at: Time.now - 3600,
        synchronization_status: "ready", timeline_access: "push", version: "17",
      )
      # Standby with invalid AMI (newer)
      PostgresServer.create(
        timeline: aws_timeline, resource_id: aws_resource.id, vm_id: vm2.id,
        is_representative: false, created_at: Time.now,
        synchronization_status: "ready", timeline_access: "push", version: "17",
      )

      expect(aws_resource.upgrade_candidate_server).to eq(standby1)
    end
  end

  describe "#lockout_mechanisms" do
    it "returns pg_stop, hba, and host_routing for metal resources" do
      expect(postgres_resource.lockout_mechanisms).to eq(["pg_stop", "hba", "host_routing"])
    end

    it "returns pg_stop, hba, and detach_nic for AWS resources" do
      aws_location = Location.create(
        name: "us-east-1-lockout", provider: "aws", display_name: "aws",
        ui_name: "aws", visible: true,
      )
      aws_resource = described_class.create(
        name: "pg-aws-lockout", superuser_password: "dummy-password", ha_type: "none",
        target_version: "17", location_id: aws_location.id, project_id: project.id,
        user_config: {}, pgbouncer_user_config: {}, target_vm_size: "standard-2",
        target_storage_size_gib: 64,
      )
      expect(aws_resource.lockout_mechanisms).to eq(["pg_stop", "hba", "detach_nic"])
    end
  end

  describe "#boot_image" do
    it "returns the metal image for the image family" do
      expect(postgres_resource.boot_image("16", "x64", "ubuntu-2204")).to eq("postgres-ubuntu-2204")
    end

    it "delegates to the location's pg_aws_ami for AWS resources" do
      aws_location = Location.create(
        name: "us-west-2-boot-image", provider: "aws", display_name: "aws",
        ui_name: "aws", visible: true,
      )
      aws_resource = described_class.create(
        name: "pg-aws-boot-image", superuser_password: "dummy-password", ha_type: "none",
        target_version: "17", location_id: aws_location.id, project_id: project.id,
        user_config: {}, pgbouncer_user_config: {}, target_vm_size: "standard-2",
        target_storage_size_gib: 64,
      )
      PgAwsAmi.create(aws_location_name: aws_location.name, aws_ami_id: "ami-12345678", pg_version: "17", arch: "x64")
      PgAwsAmi.create(aws_location_name: aws_location.name, aws_ami_id: "ami-2604abcd", pg_version: "17", arch: "x64", family: "ubuntu-2604")

      expect(aws_resource.boot_image("17", "x64", "ubuntu-2204")).to eq("ami-12345678")
      expect(aws_resource.boot_image("17", "x64", "ubuntu-2604")).to eq("ami-2604abcd")
    end
  end

  it "returns has_enough_ready_servers correctly when not upgrading" do
    # Create a server that doesn't need recycling and has strand.label == "wait"
    vm = create_hosted_vm(project, private_subnet, "pg-vm-ready")
    vm_host = create_vm_host
    storage_device = StorageDevice.create(name: "nvme0", vm_host_id: vm_host.id, total_storage_gib: 100, available_storage_gib: 80)
    VmStorageVolume.create(vm_id: vm.id, boot: false, size_gib: 64, disk_index: 1, storage_device_id: storage_device.id)
    server = PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm.id,
      is_representative: true, synchronization_status: "ready", timeline_access: "push", version: "17")
    Strand.create_with_id(server, prog: "Postgres::PostgresServerNexus", label: "wait")

    postgres_resource.update(ha_type: PostgresResource::HaType::NONE)
    expect(postgres_resource.has_enough_ready_servers?).to be(true)
    postgres_resource.update(ha_type: PostgresResource::HaType::ASYNC)
    expect(postgres_resource.has_enough_ready_servers?).to be(false)
  end

  it "returns has_enough_ready_servers correctly when upgrading and the candidate is not present" do
    # Create representative server with version 16
    vm_rep = create_hosted_vm(project, private_subnet, "pg-vm-rep-no-candidate")
    PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm_rep.id,
      is_representative: true, synchronization_status: "ready", timeline_access: "push", version: "16")
    postgres_resource.update(target_version: "17")

    # No upgrade_candidate_server exists (would need specific boot image setup)
    expect(postgres_resource).to receive(:upgrade_candidate_server).at_least(:once).and_return(nil)
    expect(postgres_resource.has_enough_ready_servers?).to be(false)
  end

  it "returns has_enough_ready_servers correctly when upgrading and the candidate is not in wait state" do
    # Create representative server with version 16
    vm_rep = create_hosted_vm(project, private_subnet, "pg-vm-rep-not-ready")
    PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm_rep.id,
      is_representative: true, synchronization_status: "ready", timeline_access: "push", version: "16")
    postgres_resource.update(target_version: "17")

    vm = create_hosted_vm(project, private_subnet, "pg-vm-candidate-not-ready")
    candidate_server = PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm.id,
      synchronization_status: "ready", timeline_access: "push", version: "17")
    Strand.create_with_id(candidate_server, prog: "Postgres::PostgresServerNexus", label: "wait_bootstrap_rhizome")

    expect(postgres_resource).to receive(:upgrade_candidate_server).at_least(:once).and_return(candidate_server)
    expect(postgres_resource.has_enough_ready_servers?).to be(false)
  end

  it "returns has_enough_ready_servers correctly when upgrading and the candidate is ready" do
    # Create representative server with version 16
    vm_rep = create_hosted_vm(project, private_subnet, "pg-vm-rep-ready")
    PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm_rep.id,
      is_representative: true, synchronization_status: "ready", timeline_access: "push", version: "16")
    postgres_resource.update(target_version: "17")

    vm = create_hosted_vm(project, private_subnet, "pg-vm-candidate-ready")
    candidate_server = PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm.id,
      synchronization_status: "ready", timeline_access: "push", version: "17")
    Strand.create_with_id(candidate_server, prog: "Postgres::PostgresServerNexus", label: "wait")

    expect(postgres_resource).to receive(:upgrade_candidate_server).at_least(:once).and_return(candidate_server)
    expect(postgres_resource.has_enough_ready_servers?).to be(true)
  end

  it "returns needs_convergence correctly when server needs recycling" do
    vm = create_hosted_vm(project, private_subnet, "pg-vm-needs-recycle")
    # Create server with version 16 while target_version is 17 -> needs_recycling? returns true
    server = PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm.id,
      is_representative: true, synchronization_status: "ready", timeline_access: "push", version: "16")
    Strand.create_with_id(server, prog: "Postgres::PostgresServerNexus", label: "wait")

    postgres_resource.update(ha_type: PostgresResource::HaType::NONE)
    expect(postgres_resource.needs_convergence?).to be(true)
  end

  it "returns needs_convergence correctly when server count mismatch" do
    vm = create_hosted_vm(project, private_subnet, "pg-vm-count-mismatch")
    vm_host = create_vm_host
    storage_device = StorageDevice.create(name: "nvme0", vm_host_id: vm_host.id, total_storage_gib: 100, available_storage_gib: 80)
    VmStorageVolume.create(vm_id: vm.id, boot: false, size_gib: 64, disk_index: 1, storage_device_id: storage_device.id)
    PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm.id,
      is_representative: true, synchronization_status: "ready", timeline_access: "push", version: "17")

    # 1 server but ha_type requires 2
    postgres_resource.update(ha_type: PostgresResource::HaType::ASYNC)
    expect(postgres_resource.needs_convergence?).to be(true)
  end

  it "returns needs_convergence correctly when no convergence needed" do
    vm = create_hosted_vm(project, private_subnet, "pg-vm-no-converge")
    vm_host = create_vm_host
    storage_device = StorageDevice.create(name: "nvme0", vm_host_id: vm_host.id, total_storage_gib: 100, available_storage_gib: 80)
    VmStorageVolume.create(vm_id: vm.id, boot: false, size_gib: 64, disk_index: 1, storage_device_id: storage_device.id)
    PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm.id,
      is_representative: true, synchronization_status: "ready", timeline_access: "push", version: "17")

    # 1 server, ha_type requires 1, no recycling needed
    postgres_resource.update(ha_type: PostgresResource::HaType::NONE)
    expect(postgres_resource.needs_convergence?).to be(false)
  end

  it "returns needs_convergence correctly when upgrading" do
    vm = create_hosted_vm(project, private_subnet, "pg-vm-upgrade-converge")
    vm_host = create_vm_host
    storage_device = StorageDevice.create(name: "nvme0", vm_host_id: vm_host.id, total_storage_gib: 100, available_storage_gib: 80)
    VmStorageVolume.create(vm_id: vm.id, boot: false, size_gib: 64, disk_index: 1, storage_device_id: storage_device.id)
    server = PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm.id,
      is_representative: true, synchronization_status: "ready", timeline_access: "push", version: "16")
    Strand.create_with_id(server, prog: "Postgres::PostgresServerNexus", label: "wait")

    # version 16, target 17 -> needs upgrade
    postgres_resource.update(ha_type: PostgresResource::HaType::NONE, target_version: "17")
    expect(postgres_resource.needs_convergence?).to be(true)
  end

  it "needs_sync_replication? is true only for sync HA" do
    postgres_resource.update(ha_type: PostgresResource::HaType::SYNC)
    expect(postgres_resource.needs_sync_replication?).to be(true)
    postgres_resource.update(ha_type: PostgresResource::HaType::ASYNC)
    expect(postgres_resource.needs_sync_replication?).to be(false)
    postgres_resource.update(ha_type: PostgresResource::HaType::NONE)
    expect(postgres_resource.needs_sync_replication?).to be(false)
  end

  describe "#target_storage_capacity_gib" do
    it "converts AWS instance-store capacity from decimal GB to binary GiB" do
      aws_location = Location.create(name: "us-east-1", provider: "aws", display_name: "aws-us-east-1", ui_name: "aws-us-east-1", visible: true)
      resource = create_postgres_resource(project:, location_id: aws_location.id)
      resource.update(target_storage_size_gib: 937)
      expect(resource.target_storage_capacity_gib).to be_within(0.01).of(872.65)
    end

    it "leaves metal storage sizes as binary GiB" do
      postgres_resource.update(target_storage_size_gib: 937)
      expect(postgres_resource.target_storage_capacity_gib).to eq(937.0)
    end
  end

  describe "#latest_backup_too_large_for_target?" do
    before do
      create_postgres_server(resource: postgres_resource, timeline:)
      postgres_resource.update(target_storage_size_gib: 256)
    end

    it "returns true when latest backup size exceeds target" do
      timeline.update(latest_backup_size_in_gib: 1024)
      expect(postgres_resource.latest_backup_too_large_for_target?).to be(true)
    end

    it "returns false when latest backup size fits target" do
      timeline.update(latest_backup_size_in_gib: 100)
      expect(postgres_resource.latest_backup_too_large_for_target?).to be(false)
    end

    it "applies the scale-down headroom only when shrinking storage" do
      timeline.update(latest_backup_size_in_gib: 205)

      # Same size, so no headroom and 205 still fits 256.
      same_size = create_postgres_resource(project:, location_id:)
      same_size.update(target_storage_size_gib: 256)
      create_postgres_server(resource: same_size, timeline:)
      expect(same_size.latest_backup_too_large_for_target?).to be(false)

      # Shrinking 512 to 256, so 205 exceeds the 256 * 0.8 = 204.8 threshold.
      shrinking = create_postgres_resource(project:, location_id:)
      shrinking.update(target_storage_size_gib: 512)
      create_postgres_server(resource: shrinking, timeline:)
      shrinking.update(target_storage_size_gib: 256)
      expect(shrinking.latest_backup_too_large_for_target?).to be(true)
    end

    it "treats a resource with no server yet as initial provisioning" do
      parent = create_postgres_resource(project:, location_id:)
      parent.update(target_storage_size_gib: 256)
      create_postgres_server(resource: parent, timeline:)
      timeline.update(latest_backup_size_in_gib: 205)

      replica = create_postgres_resource(project:, location_id:)
      replica.update(parent_id: parent.id, target_storage_size_gib: 256)
      expect(replica.latest_backup_too_large_for_target?).to be(false)
    end

    it "compares against the binary-GiB filesystem for AWS storage" do
      aws_location = Location.create(name: "us-east-1", provider: "aws", display_name: "aws-us-east-1", ui_name: "aws-us-east-1", visible: true)
      LocationCredentialAws.create_with_id(aws_location, access_key: "k", secret_key: "s")
      LocationAz.create(location_id: aws_location.id, az: "a", zone_id: "usw2-az1")
      aws_timeline = create_postgres_timeline(location_id: aws_location.id)
      resource = create_postgres_resource(project:, location_id: aws_location.id)
      resource.update(target_storage_size_gib: 1875)
      create_postgres_server(resource:, timeline: aws_timeline)
      resource.update(target_storage_size_gib: 937)

      # 720 exceeds the converted 872.65 * 0.8 = 698.1 threshold but fits the raw
      # 937 * 0.8 = 749.6 one, so it only trips after conversion.
      aws_timeline.update(latest_backup_size_in_gib: 720)
      expect(described_class[resource.id].latest_backup_too_large_for_target?).to be(true)
      aws_timeline.update(latest_backup_size_in_gib: 600)
      expect(described_class[resource.id].latest_backup_too_large_for_target?).to be(false)
    end

    it "consults the parent's timeline for read replicas" do
      parent_timeline = create_postgres_timeline(location_id:)
      parent_timeline.update(latest_backup_size_in_gib: 1024)
      parent_resource = create_postgres_resource(project:, location_id:)
      create_postgres_server(resource: parent_resource, timeline: parent_timeline)
      postgres_resource.update(parent_id: parent_resource.id)

      expect(postgres_resource.latest_backup_too_large_for_target?).to be(true)
    end
  end

  describe "#wal_since_latest_backup_too_large?" do
    let(:primary) { create_postgres_server(resource: postgres_resource, timeline:) }

    before do
      timeline.update(latest_backup_size_in_gib: 1, latest_backup_lsn: "1/0")
    end

    it "returns true when more WAL than the backup size was written since the backup" do
      primary.update_last_known_lsn("1/40000001")
      expect(postgres_resource.wal_since_latest_backup_too_large?).to be(true)
    end

    it "returns false when the WAL since the backup fits in the backup size" do
      primary.update_last_known_lsn("1/40000000")
      expect(postgres_resource.wal_since_latest_backup_too_large?).to be(false)
    end

    it "returns false when the current LSN is unknown" do
      primary
      expect(postgres_resource.wal_since_latest_backup_too_large?).to be(false)
    end

    it "returns false when the backup LSN is unknown" do
      primary.update_last_known_lsn("9/0")
      timeline.update(latest_backup_lsn: nil)
      expect(postgres_resource.wal_since_latest_backup_too_large?).to be(false)
    end

    it "measures against the parent's primary for read replicas" do
      parent_resource = create_postgres_resource(project:, location_id:)
      create_postgres_server(resource: parent_resource, timeline:).update_last_known_lsn("1/40000001")
      replica = create_postgres_resource(project:, location_id:)
      replica.update(parent_id: parent_resource.id)

      expect(replica.wal_since_latest_backup_too_large?).to be(true)
    end
  end

  it "#pg_firewall_rules returns empty array when there is no customer firewall" do
    # Set up private_subnet so customer_firewall query works (returns nil since no matching firewall)
    postgres_resource.update(private_subnet_id: private_subnet.id)
    expect(postgres_resource.pg_firewall_rules).to eq []
  end

  describe "display_state" do
    def create_representative_server(strand_label:)
      vm = create_hosted_vm(project, private_subnet, "pg-vm-#{SecureRandom.hex(4)}")
      server = PostgresServer.create(
        timeline:, resource_id: postgres_resource.id, vm_id: vm.id,
        is_representative: true, synchronization_status: "ready",
        timeline_access: "push", version: "17",
      )
      Strand.create_with_id(server, prog: "Postgres::PostgresServerNexus", label: strand_label)
      server
    end

    it "returns 'deleting' when destroy semaphore is set" do
      postgres_resource.incr_destroy
      expect(postgres_resource.display_state).to eq("deleting")
    end

    it "returns 'deleting' when destroying semaphore is set" do
      postgres_resource.incr_destroying
      expect(postgres_resource.display_state).to eq("deleting")
    end

    it "returns 'unavailable' when representative server's strand label is 'unavailable'" do
      create_representative_server(strand_label: "unavailable")
      expect(postgres_resource.display_state).to eq("unavailable")
    end

    it "returns 'unavailable' when representative server's strand label is 'lockout'" do
      create_representative_server(strand_label: "lockout")
      expect(postgres_resource.display_state).to eq("unavailable")
    end

    it "returns 'unavailable' when representative server's strand label is 'wait_lockout_attempt'" do
      create_representative_server(strand_label: "wait_lockout_attempt")
      expect(postgres_resource.display_state).to eq("unavailable")
    end

    it "returns 'unavailable' when representative server's strand label is 'wait_locked_out'" do
      create_representative_server(strand_label: "wait_locked_out")
      expect(postgres_resource.display_state).to eq("unavailable")
    end

    it "returns 'restoring_backup' when representative server's strand label is 'initialize_database_from_backup'" do
      create_representative_server(strand_label: "initialize_database_from_backup")
      expect(postgres_resource.display_state).to eq("restoring_backup")
    end

    it "returns 'replaying_wal' when representative server's strand label is 'wait_catch_up'" do
      create_representative_server(strand_label: "wait_catch_up")
      expect(postgres_resource.display_state).to eq("replaying_wal")
    end

    it "returns 'replaying_wal' when representative server's strand label is 'wait_synchronization'" do
      create_representative_server(strand_label: "wait_synchronization")
      expect(postgres_resource.display_state).to eq("replaying_wal")
    end

    it "returns 'finalizing_restore' when representative server's strand label is 'wait_recovery_completion'" do
      create_representative_server(strand_label: "wait_recovery_completion")
      expect(postgres_resource.display_state).to eq("finalizing_restore")
    end

    it "returns 'restarting' while the representative server has a restart pending" do
      create_representative_server(strand_label: "wait")
      postgres_resource.representative_server.incr_restart
      expect(postgres_resource.display_state).to eq("restarting")
    end

    it "returns 'running' when strand label is 'wait' and has no children" do
      create_representative_server(strand_label: "wait")
      expect(postgres_resource.display_state).to eq("running")
    end

    it "returns 'creating' when strand is 'wait_server'" do
      create_representative_server(strand_label: "wait")
      postgres_resource.strand.update(label: "wait_server")
      expect(postgres_resource.display_state).to eq("creating")
    end
  end

  describe "#backup_start_hours_overlapping_maintenance_window" do
    it "is empty without a maintenance window" do
      expect(postgres_resource.backup_start_hours_overlapping_maintenance_window(24)).to eq([])
    end

    it "lists the start hours whose slots start within the maintenance hours" do
      postgres_resource.update(maintenance_window_start_at: 3)
      expect(postgres_resource.backup_start_hours_overlapping_maintenance_window(24)).to eq([3, 4])
      expect(postgres_resource.backup_start_hours_overlapping_maintenance_window(12)).to eq([3, 4, 15, 16])
    end
  end

  describe "#backup_window_overlaps_maintenance_window?" do
    before { create_postgres_server(resource: postgres_resource, timeline:) }

    def overlaps?(maintenance_start, backup_start, period)
      postgres_resource.update(maintenance_window_start_at: maintenance_start)
      timeline.update(backup_window_start_at: backup_start, backup_period_hours: period, backup_retention_days: 35)
      postgres_resource.reload.backup_window_overlaps_maintenance_window?
    end

    it "is false without a maintenance window or a backup window" do
      expect(overlaps?(nil, 3, 24)).to be(false)
      expect(overlaps?(3, nil, 24)).to be(false)
    end

    it "compares the daily slot hours with the maintenance hours" do
      expect(overlaps?(3, 3, 24)).to be(true)
      expect(overlaps?(3, 4, 24)).to be(true)
      expect(overlaps?(3, 0, 24)).to be(false)
      expect(overlaps?(3, 5, 24)).to be(false)
    end

    it "wraps around midnight" do
      expect(overlaps?(23, 0, 24)).to be(true)
      expect(overlaps?(22, 2, 24)).to be(false)
    end

    it "is false for a database that is not primary" do
      postgres_resource.representative_server.update(timeline_access: "fetch")
      expect(overlaps?(3, 3, 24)).to be(false)
    end

    it "accounts for every slot of a sub-daily period" do
      expect(overlaps?(15, 3, 12)).to be(true)
      expect(overlaps?(8, 3, 12)).to be(false)
    end

    it "uses the starting hour of multi-day periods" do
      expect(overlaps?(3, 4, 48)).to be(true)
      expect(overlaps?(3, 8, 168)).to be(false)
    end
  end

  it "returns in_maintenance_window? correctly" do
    # nil maintenance_window means always in maintenance window
    postgres_resource.update(maintenance_window_start_at: nil)
    expect(postgres_resource.in_maintenance_window?).to be(true)

    # With specific window hour, test time-based logic
    postgres_resource.update(maintenance_window_start_at: 1)
    expect(Time).to receive(:now).and_return(Time.utc(2025, 5, 1, 2), Time.utc(2025, 5, 1, 4), Time.utc(2025, 5, 1, 0))
    expect(postgres_resource.in_maintenance_window?).to be(true)
    expect(postgres_resource.in_maintenance_window?).to be(false)
    expect(postgres_resource.in_maintenance_window?).to be(false)
  end

  # 2025-05-01 10:30Z is a Thursday (bit index 3 in DAYS_OF_WEEK).
  it "is in the window on an enabled day" do
    postgres_resource.update(maintenance_window_start_at: 10, maintenance_window_days_bitmask: 1 << 3)
    expect(Time).to receive(:now).and_return(Time.utc(2025, 5, 1, 10, 30))
    expect(postgres_resource.in_maintenance_window?).to be(true)
  end

  it "is not in the window on a disabled day" do
    postgres_resource.update(maintenance_window_start_at: 10, maintenance_window_days_bitmask: 1 << 0) # Monday only
    expect(Time).to receive(:now).and_return(Time.utc(2025, 5, 1, 10, 30))
    expect(postgres_resource.in_maintenance_window?).to be(false)
  end

  it "treats 0 days as every day" do
    postgres_resource.update(maintenance_window_start_at: 10, maintenance_window_days_bitmask: 0)
    expect(Time).to receive(:now).and_return(Time.utc(2025, 5, 1, 10, 30))
    expect(postgres_resource.in_maintenance_window?).to be(true)
  end

  it "is not in the window outside the hours regardless of day" do
    postgres_resource.update(maintenance_window_start_at: 10, maintenance_window_days_bitmask: 1 << 3)
    expect(Time).to receive(:now).and_return(Time.utc(2025, 5, 1, 13))
    expect(postgres_resource.in_maintenance_window?).to be(false)
  end

  it "checks the day the window opened on when it wraps past midnight" do
    # Window 23:00-01:00 enabled only on Thursday; Friday 00:30 still belongs to
    # the Thursday window.
    postgres_resource.update(maintenance_window_start_at: 23, maintenance_window_days_bitmask: 1 << 3)
    expect(Time).to receive(:now).and_return(Time.utc(2025, 5, 2, 0, 30)) # Friday 00:30
    expect(postgres_resource.in_maintenance_window?).to be(true)
  end

  it "converts day names to and from the bitmask" do
    expect(described_class.maintenance_window_days_mask(nil)).to eq(0)
    expect(described_class.maintenance_window_days_mask([])).to eq(0)

    mask = described_class.maintenance_window_days_mask(["mon", "Wed", "fri"])
    expect(mask).to eq((1 << 0) | (1 << 2) | (1 << 4))

    postgres_resource.update(maintenance_window_days_bitmask: mask)
    expect(postgres_resource.maintenance_window_day_names).to eq(["mon", "wed", "fri"])

    postgres_resource.update(maintenance_window_days_bitmask: 0)
    expect(postgres_resource.maintenance_window_day_names).to eq([])
  end

  it "raises on an invalid day name" do
    expect { described_class.maintenance_window_days_mask(["funday"]) }.to raise_error(Validation::ValidationFailed, /maintenance_window_days/)
  end

  it "checks whether a storage size fits the observed disk usage" do
    # A scale down needs the usage to stay below 80% of the requested size.
    expect(postgres_resource.storage_size_fits_usage?(128, 102.4)).to be(true)
    expect(postgres_resource.storage_size_fits_usage?(128, 102.5)).to be(false)
  end

  it "labels the maintenance window" do
    expect(postgres_resource.maintenance_window_label).to be_nil

    postgres_resource.update(maintenance_window_start_at: 22)
    expect(postgres_resource.maintenance_window_label).to eq("22:00 - 00:00 (UTC)")

    postgres_resource.update(maintenance_window_days_bitmask: described_class.maintenance_window_days_mask(["mon", "thu"]))
    expect(postgres_resource.maintenance_window_label).to eq("Mon, Thu, 22:00 - 00:00 (UTC)")
  end

  describe "#pending_platform_maintenance?" do
    def create_rep_server(version: "17")
      vm = create_hosted_vm(project, private_subnet, "pg-vm-#{SecureRandom.hex(4)}")
      server = PostgresServer.create(
        timeline:, resource_id: postgres_resource.id, vm_id: vm.id,
        is_representative: true, synchronization_status: "ready",
        timeline_access: "push", version:,
      )
      Strand.create_with_id(server, prog: "Postgres::PostgresServerNexus", label: "wait")
      server
    end

    it "is true when a server is marked for recycle" do
      create_rep_server.incr_recycle
      expect(postgres_resource.reload.pending_platform_maintenance?).to be(true)
    end

    it "is false for a customer-initiated major version upgrade" do
      create_rep_server(version: "17")
      postgres_resource.update(target_version: "18")
      expect(postgres_resource.reload.pending_platform_maintenance?).to be(false)
    end

    it "is false for system-health recycles (lagging/unavailable)" do
      server = create_rep_server
      server.incr_recycle_lagging_read_replica
      server.incr_recycle_unavailable_server
      expect(postgres_resource.reload.pending_platform_maintenance?).to be(false)
    end

    it "is false when nothing is marked for recycle" do
      create_rep_server
      expect(postgres_resource.reload.pending_platform_maintenance?).to be(false)
    end
  end

  it "returns target_standby_count correctly" do
    postgres_resource.update(ha_type: PostgresResource::HaType::NONE)
    expect(postgres_resource.target_standby_count).to eq(0)
    postgres_resource.update(ha_type: PostgresResource::HaType::ASYNC)
    expect(postgres_resource.target_standby_count).to eq(1)
    postgres_resource.update(ha_type: PostgresResource::HaType::SYNC)
    expect(postgres_resource.target_standby_count).to eq(2)
  end

  it "returns target_server_count correctly" do
    postgres_resource.update(ha_type: PostgresResource::HaType::NONE)
    expect(postgres_resource.target_server_count).to eq(1)
    postgres_resource.update(ha_type: PostgresResource::HaType::ASYNC)
    expect(postgres_resource.target_server_count).to eq(2)
    postgres_resource.update(ha_type: PostgresResource::HaType::SYNC)
    expect(postgres_resource.target_server_count).to eq(3)
  end

  describe "check_all_dns_records" do
    let(:dns_zone) { DnsZone.create(project_id: project.id, name: "pg.example.com") }

    it "returns empty array if the resource does not have a DNS zone" do
      expect(postgres_resource.check_all_dns_records).to eq []
    end

    it "returns empty array if the resource does not have a representative_server" do
      expect(Config).to receive(:postgres_service_project_id).and_return(project.id)
      expect(Config).to receive(:postgres_service_hostname_v3).and_return("pg.example.com")
      dns_zone
      expect(postgres_resource.check_all_dns_records).to eq []
    end

    context "with DNS zone" do
      before do
        allow(Config).to receive_messages(postgres_service_project_id: project.id, postgres_service_hostname_v3: "pg.example.com")
        dns_zone
        vm = create_hosted_vm(project, private_subnet, "pg-vm")
        PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm.id, is_representative: true, synchronization_status: "ready", timeline_access: "push", version: "17")
      end

      it "resolves using the expected DNS servers" do
        expect(DnsChecker).to receive(:open).with(contain_exactly("10.0.1.1", "10.0.2.2", "10.1.1.1", "10.1.2.2"))
        2.times do
          server = DnsServer.create(name: "ns#{it}.ubicloud.com")
          dns_zone.add_dns_server(server)
          vm1 = create_vm(name: "vm#{it}1")
          vm2 = create_vm(name: "vm#{it}2")
          add_ipv4_to_vm(vm1, "10.#{it}.1.1")
          add_ipv4_to_vm(vm2, "10.#{it}.2.2")
          server.add_vm(vm1)
          server.add_vm(vm2)
        end
        postgres_resource.check_all_dns_records
      end

      context "with representative server" do
        let(:checker) { DnsChecker::Checker.new(nil) }

        before do
          # Currently not needed for these specs, but in case an actual nameserver IP is needed later:
          # server = DnsServer.create(name: "ns#{it}.ubicloud.com")
          # dns_zone.add_dns_server(server)
          # vm = create_vm(name: "vm1")
          # add_ipv4_to_vm(vm, "10.0.1.1")
          # server.add_vm(vm)
          expect(DnsChecker::Checker).to receive(:new).and_return(checker)
          add_ipv4_to_vm(postgres_resource.representative_server.vm, "10.1.2.3")
          postgres_resource.representative_server.vm.update(ephemeral_net6: "fe80::/80")
        end

        it "resolves CNAME record for AWS databases" do
          location = Location.create(display_name: "a1", name: "a1", ui_name: "a1", visible: true, provider: "aws")
          postgres_resource.update(location_id: location.id)
          AwsInstance.create_with_id(postgres_resource.representative_server.vm.id, ipv4_dns_name: "foo")
          expect(checker).to receive(:check).with(:CNAME, postgres_resource.hostname, "foo.")
          expect(postgres_resource.check_all_dns_records).to eq []
        end

        it "resolves A and AAAA records for metal databases" do
          # AAAA not added by default, need to add it
          postgres_resource.dns_zone.insert_record(type: "AAAA", record_name: postgres_resource.hostname, data: "fe80::2", ttl: 30)

          expect(checker).to receive(:check).with(:A, postgres_resource.hostname, "10.1.2.3")
          expect(checker).to receive(:check).with(:AAAA, postgres_resource.hostname, "fe80::2")
          expect(checker).to receive(:check).with(:A, postgres_resource.private_hostname, postgres_resource.representative_server.vm.private_ipv4_string)
          expect(checker).to receive(:check).with(:AAAA, postgres_resource.private_hostname, postgres_resource.representative_server.vm.private_ipv6_string)
          expect(postgres_resource.check_all_dns_records).to eq []
        end

        it "resolves A records but no private AAAA record for GCP databases" do
          postgres_resource.update(location_id: Location[name: "gcp-us-central1"].id)
          expect(checker).to receive(:check).with(:A, postgres_resource.hostname, "10.1.2.3")
          expect(checker).to receive(:check).with(:A, postgres_resource.private_hostname, postgres_resource.representative_server.vm.private_ipv4_string)
          expect(postgres_resource.check_all_dns_records).to eq []
        end

        it "does not attempt to resolve AAAA public record for old metal databases lacking one" do
          postgres_resource.update(created_at: Time.utc(2025))
          expect(checker).to receive(:check).with(:A, postgres_resource.hostname, "10.1.2.3")
          expect(checker).to receive(:check).with(:A, postgres_resource.private_hostname, postgres_resource.representative_server.vm.private_ipv4_string)
          expect(checker).to receive(:check).with(:AAAA, postgres_resource.private_hostname, postgres_resource.representative_server.vm.private_ipv6_string)
          expect(postgres_resource.check_all_dns_records).to eq []
        end

        it "returns failures" do
          location = Location.create(display_name: "a1", name: "a1", ui_name: "a1", visible: true, provider: "aws")
          postgres_resource.update(location_id: location.id)
          AwsInstance.create_with_id(postgres_resource.representative_server.vm.id, ipv4_dns_name: "foo")
          expect(checker).to receive(:check) do |type, record_name, expected_value|
            checker.failures << {type:, record_name:, expected_value:, actual_value: "bar."}
          end
          expect(postgres_resource.check_all_dns_records).to eq [
            {type: :CNAME, record_name: postgres_resource.hostname, expected_value: "foo.", actual_value: "bar."},
          ]
        end
      end
    end
  end

  describe "#ongoing_failover?" do
    def create_server_with_strand(label:)
      vm = create_hosted_vm(project, private_subnet, "pg-vm-#{SecureRandom.hex(4)}")
      server = PostgresServer.create(
        timeline:, resource_id: postgres_resource.id, vm_id: vm.id,
        synchronization_status: "ready", timeline_access: "push", version: "17",
      )
      Strand.create_with_id(server, prog: "Postgres::PostgresServerNexus", label:)
      server
    end

    it "returns false if there is no ongoing failover" do
      create_server_with_strand(label: "wait")
      create_server_with_strand(label: "wait")
      expect(postgres_resource.ongoing_failover?).to be false
    end

    it "returns true if there is an ongoing failover" do
      create_server_with_strand(label: "taking_over")
      create_server_with_strand(label: "wait")
      expect(postgres_resource.ongoing_failover?).to be true
    end
  end

  describe "#hostname_suffix" do
    before do
      postgres_resource.project_id = nil
    end

    it "returns default hostname suffix if project is nil for hostname version v2" do
      postgres_resource.hostname_version = "v2"
      expect(postgres_resource.hostname_suffix).to eq(Config.postgres_service_hostname)
    end

    it "returns default hostname suffix if project is nil for hostname version v3" do
      expect(postgres_resource.hostname_suffix).to eq(Config.postgres_service_hostname_v3)
    end
  end

  describe "\#{,cert_}{,private_}hostname" do
    it "uses IPv4 representative server address for no dns zone" do
      vm = create_hosted_vm(project, private_subnet, "pg-vm")
      PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm.id, is_representative: true, synchronization_status: "ready", timeline_access: "push", version: "17")
      AssignedVmAddress.create(dst_vm_id: vm.id, ip: "1.2.3.4/32")
      expect(postgres_resource.hostname).to eq "1.2.3.4"
      expect(postgres_resource.private_hostname).to eq postgres_resource.representative_server.vm.private_ipv4_string
      expect(postgres_resource.cert_hostname).to eq "1.2.3.4"
      expect(postgres_resource.cert_private_hostname).to eq postgres_resource.representative_server.vm.private_ipv4_string
    end

    it "with dns zone, handles hostname version v1/v2/v3" do
      expect(Config).to receive(:postgres_service_project_id).and_return(project.id).at_least(:once)
      DnsZone.create(project_id: project.id, name: Config.postgres_service_hostname)

      postgres_resource.hostname_version = "v1"
      expect(postgres_resource.hostname).to eq "pg-name.postgres.ubicloud.com"
      expect(postgres_resource.private_hostname).to eq "private.pg-name.postgres.ubicloud.com"
      expect(postgres_resource.cert_hostname).to eq "pg-name.postgres.ubicloud.com"
      expect(postgres_resource.cert_private_hostname).to eq "private.pg-name.postgres.ubicloud.com"

      postgres_resource.hostname_version = "v2"
      expect(postgres_resource.hostname).to eq "pg-name.#{postgres_resource.ubid}.postgres.ubicloud.com"
      expect(postgres_resource.private_hostname).to eq "private.pg-name.#{postgres_resource.ubid}.postgres.ubicloud.com"
      expect(postgres_resource.cert_hostname).to eq "pg-name.#{postgres_resource.ubid}.postgres.ubicloud.com"
      expect(postgres_resource.cert_private_hostname).to eq "private.pg-name.#{postgres_resource.ubid}.postgres.ubicloud.com"

      postgres_resource.hostname_version = "v3"
      expect(postgres_resource.hostname).to eq "pg-name.#{postgres_resource.ubid}.pg.ubicloud.app"
      expect(postgres_resource.private_hostname).to eq "pg-name.#{postgres_resource.ubid}.private.pg.ubicloud.app"
      expect(postgres_resource.cert_hostname).to eq "*.#{postgres_resource.ubid}.pg.ubicloud.app"
      expect(postgres_resource.cert_private_hostname).to eq "*.#{postgres_resource.ubid}.private.pg.ubicloud.app"
    end
  end

  describe "#upgrade_stage" do
    it "returns nil if there's no ongoing upgrade" do
      # No child strands by default
      expect(postgres_resource.upgrade_stage).to be_nil
    end

    it "returns the upgrade stage if there's an ongoing upgrade" do
      # Create child strand with the ConvergePostgresResource prog
      Strand.create(
        prog: "Postgres::ConvergePostgresResource",
        label: "upgrade_standby",
        parent_id: postgres_resource.strand.id,
      )
      expect(postgres_resource.upgrade_stage).to eq("upgrade_standby")
    end
  end

  describe "#upgrade_status" do
    it "returns failed if the postgres resource upgrade failed" do
      Strand.create(prog: "Postgres::ConvergePostgresResource", label: "upgrade_failed", parent_id: postgres_resource.strand.id)
      expect(postgres_resource.upgrade_status).to eq("failed")
    end

    it "returns not_running if the postgres resource does not need upgrade" do
      # Create representative server with matching version so version == target_version
      vm = create_hosted_vm(project, private_subnet, "pg-vm-no-upgrade")
      PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm.id,
        is_representative: true, synchronization_status: "ready", timeline_access: "push", version: "17")
      expect(postgres_resource.upgrade_status).to eq("not_running")
    end

    it "returns running if the postgres resource upgrade is in progress" do
      # Create child strand with upgrade label and ensure target_version != version
      Strand.create(prog: "Postgres::ConvergePostgresResource", label: "upgrade_standby", parent_id: postgres_resource.strand.id)
      postgres_resource.update(target_version: "17")
      # version returns representative_server.version or target_version, so create server with version 16
      vm = create_hosted_vm(project, private_subnet, "pg-vm-upgrade")
      PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm.id, is_representative: true,
        synchronization_status: "ready", timeline_access: "push", version: "16")
      expect(postgres_resource.upgrade_status).to eq("running")
    end
  end

  describe "#upgrade_failure" do
    it "returns an empty hash without a failed upgrade" do
      expect(postgres_resource.upgrade_failure).to eq({})
    end

    it "handles an upgrade failure without saved details" do
      Strand.create(prog: "Postgres::ConvergePostgresResource", label: "upgrade_failed", parent_id: postgres_resource.strand.id)
      expect(postgres_resource.upgrade_failure).to eq({})
    end

    it "returns the saved failure message and details" do
      failure = {"upgrade_error" => "Upgrade validation failed.", "upgrade_error_details" => [{"Setting" => "max_connections"}], "upgrade_retryable" => true}
      Strand.create(prog: "Postgres::ConvergePostgresResource", label: "upgrade_failed", parent_id: postgres_resource.strand.id, stack: [failure])
      expect(postgres_resource.upgrade_failure).to eq(failure)
    end
  end

  describe "upgrade retries" do
    let(:primary) do
      create_postgres_server(resource: postgres_resource, timeline:).tap do |server|
        server.update(version: "17")
        server.strand.update(label: "wait")
      end
    end
    let(:failed_workflow) do
      Strand.create(prog: "Postgres::ConvergePostgresResource", label: "upgrade_failed", parent_id: postgres_resource.strand.id,
        schedule: Time.now + 6 * 60 * 60, stack: [{"subject_id" => postgres_resource.id, "upgrade_error" => "Preflight failed", "upgrade_retryable" => true}])
    end

    before do
      primary
      postgres_resource.update(target_version: "18")
      failed_workflow
    end

    it "wakes the existing workflow at the same target version and reports the retry as running" do
      expect(postgres_resource.upgrade_retryable?).to be true
      postgres_resource.retry_upgrade

      expect(failed_workflow.semaphores_dataset.where(name: "retry_upgrade").count).to eq(1)
      expect(failed_workflow.reload.schedule).to be <= Time.now
      expect(postgres_resource.reload.target_version).to eq("18")
      expect(postgres_resource.upgrade_stage).to eq("start")
      expect(postgres_resource.upgrade_status).to eq("running")
      expect(postgres_resource.upgrade_failure).to eq({})
      expect(postgres_resource.upgrade_retryable?).to be false
      expect(postgres_resource.strand.children_dataset.count).to eq(1)
    end

    it "rejects a retry without a failed workflow" do
      failed_workflow.destroy
      expect { postgres_resource.retry_upgrade }.to raise_error(Validation::ValidationFailed)
    end

    it "rejects failures that require recovery" do
      failed_workflow.update(stack: [{"subject_id" => postgres_resource.id}])
      expect { postgres_resource.retry_upgrade }.to raise_error(Validation::ValidationFailed)
    end

    it "rejects a retry when the primary is unavailable" do
      primary.strand.update(label: "unavailable")
      expect { postgres_resource.retry_upgrade }.to raise_error(Validation::ValidationFailed)
    end

    it "rejects a retry when fencing is queued" do
      primary.incr_fence
      expect { postgres_resource.retry_upgrade }.to raise_error(Validation::ValidationFailed)
    end

    it "rejects a retry during failover" do
      primary.incr_planned_take_over
      expect { postgres_resource.retry_upgrade }.to raise_error(Validation::ValidationFailed)
    end

    it "does not queue duplicate retries" do
      postgres_resource.retry_upgrade
      expect { postgres_resource.retry_upgrade }.to raise_error(Validation::ValidationFailed)
      expect(failed_workflow.semaphores_dataset.where(name: "retry_upgrade").count).to eq(1)
    end
  end

  describe "#can_upgrade?" do
    it "returns true if the postgres resource can be upgraded" do
      postgres_resource.update(target_version: "16")
      expect(postgres_resource.can_upgrade?).to be true
    end

    it "returns false if the postgres resource cannot be upgraded" do
      postgres_resource.update(target_version: PostgresResource::LATEST_VERSION)
      expect(postgres_resource.can_upgrade?).to be false
    end
  end

  describe "#ready_for_read_replica?" do
    it "returns true if the postgres resource is ready for read replica" do
      allow(postgres_resource).to receive(:needs_convergence?).and_return(false)
      allow(PostgresTimeline).to receive(:earliest_restore_time).with(postgres_resource.timeline).and_return(Time.now - 3600)
      expect(postgres_resource.ready_for_read_replica?).to be true
    end

    it "returns false if the postgres resource needs convergence" do
      allow(postgres_resource).to receive(:needs_convergence?).and_return(true)
      expect(postgres_resource.ready_for_read_replica?).to be false
    end

    it "returns false if there is no earliest restore time" do
      allow(postgres_resource).to receive(:needs_convergence?).and_return(false)
      allow(PostgresTimeline).to receive(:earliest_restore_time).with(postgres_resource.timeline).and_return(nil)
      expect(postgres_resource.ready_for_read_replica?).to be false
    end
  end

  describe "#handle_storage_auto_scale" do
    let(:vm) { create_hosted_vm(project, private_subnet, "pg-vm-auto-scale") }
    let(:server) {
      PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm.id,
        is_representative: true, synchronization_status: "ready", timeline_access: "push", version: "17")
    }

    before do
      VmStorageVolume.create(vm:, boot: false, size_gib: 64, disk_index: 1)
      server
      account = Account.create(email: "test@example.com")
      account.add_project(project)
      AccessControlEntry.create(project_id: project.id, subject_id: account.id, action_id: ActionType::NAME_MAP["Postgres:view"])
      account_with_no_access = Account.create(email: "test2@example.com")
      account_with_no_access.add_project(project)
      allow(Util).to receive(:send_email)
      allow(postgres_resource).to receive(:representative_server).and_return(server)
    end

    it "returns early and logs if disk usage check fails" do
      expect(server.vm.sshable).to receive(:_cmd).with("df --output=pcent /dat | tail -n 1").and_raise(RuntimeError, "connection refused")
      expect(Clog).to receive(:emit).with("Failed to check disk usage for #{postgres_resource.ubid}, skipping storage auto-scale check", server)
      expect(postgres_resource).not_to receive(:next_storage_auto_scale_option)
      postgres_resource.handle_storage_auto_scale
    end

    it "clears semaphores when usage drops below 77% and no pages exist" do
      expect(server.vm.sshable).to receive(:_cmd).with("df --output=pcent /dat | tail -n 1").and_return("  70%\n")
      postgres_resource.incr_storage_auto_scale_action_performed_80
      postgres_resource.incr_storage_auto_scale_canceled

      postgres_resource.handle_storage_auto_scale

      expect(Semaphore.where(strand_id: postgres_resource.strand.id, name: "storage_auto_scale_action_performed_80").count).to eq(0)
      expect(Semaphore.where(strand_id: postgres_resource.strand.id, name: "storage_auto_scale_canceled").count).to eq(0)
    end

    it "clears semaphores and resolves pages when usage drops below 77%" do
      expect(server.vm.sshable).to receive(:_cmd).with("df --output=pcent /dat | tail -n 1").and_return("  70%\n")
      postgres_resource.incr_storage_auto_scale_action_performed_80
      postgres_resource.incr_storage_auto_scale_action_performed_85
      postgres_resource.incr_storage_auto_scale_action_performed_90

      Prog::PageNexus.assemble("test", ["PGStorageAutoScaleMaxSize", postgres_resource.id], postgres_resource.ubid, resource_id: postgres_resource.id)
      Prog::PageNexus.assemble("test", ["PGStorageAutoScaleQuotaInsufficient", postgres_resource.id], postgres_resource.ubid, resource_id: postgres_resource.id)
      Prog::PageNexus.assemble("test", ["PGStorageAutoScaleCanceled", postgres_resource.id], postgres_resource.ubid, resource_id: postgres_resource.id)

      postgres_resource.handle_storage_auto_scale

      expect(Semaphore.where(strand_id: postgres_resource.strand.id, name: "storage_auto_scale_action_performed_80").count).to eq(0)
      expect(Semaphore.where(strand_id: postgres_resource.strand.id, name: "storage_auto_scale_action_performed_85").count).to eq(0)
      expect(Semaphore.where(strand_id: postgres_resource.strand.id, name: "storage_auto_scale_action_performed_90").count).to eq(0)
      expect(Semaphore.where(strand_id: Page.from_tag_parts("PGStorageAutoScaleMaxSize", postgres_resource.id).id, name: "resolve").count).to eq(1)
      expect(Semaphore.where(strand_id: Page.from_tag_parts("PGStorageAutoScaleQuotaInsufficient", postgres_resource.id).id, name: "resolve").count).to eq(1)
      expect(Semaphore.where(strand_id: Page.from_tag_parts("PGStorageAutoScaleCanceled", postgres_resource.id).id, name: "resolve").count).to eq(1)
    end

    it "clears semaphores with hysteresis (3% below threshold)" do
      expect(server.vm.sshable).to receive(:_cmd).with("df --output=pcent /dat | tail -n 1").and_return("  78%\n")
      postgres_resource.incr_storage_auto_scale_action_performed_80
      postgres_resource.incr_storage_auto_scale_action_performed_85
      postgres_resource.incr_storage_auto_scale_action_performed_90

      postgres_resource.handle_storage_auto_scale

      expect(Semaphore.where(strand_id: postgres_resource.strand.id, name: "storage_auto_scale_action_performed_80").count).to eq(1)
      expect(Semaphore.where(strand_id: postgres_resource.strand.id, name: "storage_auto_scale_action_performed_85").count).to eq(0)
      expect(Semaphore.where(strand_id: postgres_resource.strand.id, name: "storage_auto_scale_action_performed_90").count).to eq(0)
    end

    it "returns early when usage < 80%" do
      expect(server.vm.sshable).to receive(:_cmd).with("df --output=pcent /dat | tail -n 1").and_return("  79%\n")
      expect(postgres_resource).not_to receive(:next_storage_auto_scale_option)
      postgres_resource.handle_storage_auto_scale
    end

    it "returns early when usage 80-84% and 80% action already set" do
      expect(server.vm.sshable).to receive(:_cmd).with("df --output=pcent /dat | tail -n 1").and_return("  83%\n")
      postgres_resource.incr_storage_auto_scale_action_performed_80
      expect(postgres_resource).not_to receive(:next_storage_auto_scale_option)
      postgres_resource.handle_storage_auto_scale
    end

    it "returns early when usage 85-89% and 85% action already set" do
      expect(server.vm.sshable).to receive(:_cmd).with("df --output=pcent /dat | tail -n 1").and_return("  88%\n")
      postgres_resource.incr_storage_auto_scale_action_performed_85
      expect(postgres_resource).not_to receive(:next_storage_auto_scale_option)
      postgres_resource.handle_storage_auto_scale
    end

    it "returns early when 90% action already set" do
      expect(server.vm.sshable).to receive(:_cmd).with("df --output=pcent /dat | tail -n 1").and_return("  95%\n")
      postgres_resource.incr_storage_auto_scale_action_performed_90
      expect(postgres_resource).not_to receive(:next_storage_auto_scale_option)
      postgres_resource.handle_storage_auto_scale
    end

    it "does not duplicate semaphores that are already set" do
      expect(server.vm.sshable).to receive(:_cmd).with("df --output=pcent /dat | tail -n 1").and_return("  92%\n")
      postgres_resource.incr_storage_auto_scale_action_performed_80
      postgres_resource.incr_storage_auto_scale_action_performed_85

      postgres_resource.handle_storage_auto_scale

      expect(Semaphore.where(strand_id: postgres_resource.strand.id, name: "storage_auto_scale_action_performed_80").count).to eq(1)
      expect(Semaphore.where(strand_id: postgres_resource.strand.id, name: "storage_auto_scale_action_performed_85").count).to eq(1)
      expect(Semaphore.where(strand_id: postgres_resource.strand.id, name: "storage_auto_scale_action_performed_90").count).to eq(1)
    end

    it "returns early when auto-scale is already in progress" do
      postgres_resource.update(target_storage_size_gib: 128)
      expect(server.vm.sshable).to receive(:_cmd).with("df --output=pcent /dat | tail -n 1").and_return("  85%\n")
      expect(postgres_resource).not_to receive(:next_storage_auto_scale_option)
      postgres_resource.handle_storage_auto_scale
    end

    it "sends warning email at 80-89% with next option available" do
      expect(server.vm.sshable).to receive(:_cmd).with("df --output=pcent /dat | tail -n 1").and_return("  85%\n")

      postgres_resource.handle_storage_auto_scale

      expect(Semaphore.where(strand_id: postgres_resource.strand.id, name: "storage_auto_scale_action_performed_80").count).to eq(1)
      expect(Semaphore.where(strand_id: postgres_resource.strand.id, name: "storage_auto_scale_action_performed_85").count).to eq(1)
      expect(Util).to have_received(:send_email).with(
        ["test@example.com"],
        "PostgreSQL Storage Warning: pg-name at 85% capacity",
        hash_including(body: array_including(/When disk usage reaches 90%, storage will be automatically increased/)),
      )
    end

    it "creates page and sends warning email at 80-89% when at max size" do
      server.vm.update(vcpus: 60, cpu_percent_limit: 6000)
      server.vm.vm_storage_volumes.find { !it.boot }.update(size_gib: 4096)
      expect(server.vm.sshable).to receive(:_cmd).with("df --output=pcent /dat | tail -n 1").and_return("  85%\n")

      postgres_resource.handle_storage_auto_scale

      page = Page.from_tag_parts("PGStorageAutoScaleMaxSize", postgres_resource.id)
      expect(page.resource_id).to eq(postgres_resource.id)
      expect(page.severity).to eq("info")
      expect(Util).to have_received(:send_email).with(
        ["test@example.com"],
        "PostgreSQL Storage Warning: pg-name at 85% capacity",
        hash_including(body: array_including(/However, your database has already reached the maximum available storage size, so auto-scaling cannot proceed./)),
      )
    end

    it "creates page and sends warning email at 80-89% when quota insufficient" do
      server.vm.update(vcpus: 16, cpu_percent_limit: 1600)
      server.vm.vm_storage_volumes.find { !it.boot }.update(size_gib: 2048)
      project.add_quota(quota_id: ProjectQuota.default_quotas["PostgresVCpu"]["id"], value: 16)
      expect(server.vm.sshable).to receive(:_cmd).with("df --output=pcent /dat | tail -n 1").and_return("  85%\n")

      postgres_resource.handle_storage_auto_scale

      page = Page.from_tag_parts("PGStorageAutoScaleQuotaInsufficient", postgres_resource.id)
      expect(page.resource_id).to eq(postgres_resource.id)
      expect(page.severity).to eq("info")
      expect(Util).to have_received(:send_email).with(
        ["test@example.com"],
        "PostgreSQL Storage Warning: pg-name at 85% capacity",
        hash_including(body: array_including(/However, your project does not have sufficient quota, so auto-scaling cannot proceed./)),
      )
    end

    it "triggers auto-scale at 90%+ with next option available and sufficient quota" do
      expect(server.vm.sshable).to receive(:_cmd).with("df --output=pcent /dat | tail -n 1").and_return("  92%\n")

      postgres_resource.handle_storage_auto_scale

      expect(postgres_resource.reload.target_vm_size).to eq("standard-2")
      expect(postgres_resource.target_storage_size_gib).to eq(128)
      expect(Util).to have_received(:send_email).with(
        ["test@example.com"],
        "PostgreSQL Auto-Scaling: pg-name",
        hash_including(body: array_including(/We are currently preparing a new server with increased storage./)),
      )
    end

    it "allows hobby instances to upgrade to standard family during auto-scale" do
      postgres_resource.update(target_vm_size: "hobby-2", target_storage_size_gib: 128)
      server.vm.update(family: "burstable", cpu_percent_limit: 100)
      server.vm.vm_storage_volumes.find { !it.boot }.update(size_gib: 128)
      expect(server.vm.sshable).to receive(:_cmd).with("df --output=pcent /dat | tail -n 1").and_return("  92%\n")

      postgres_resource.handle_storage_auto_scale

      expect(postgres_resource.reload.target_vm_size).to eq("standard-2")
      expect(postgres_resource.target_storage_size_gib).to eq(256)
      expect(Util).to have_received(:send_email).with(
        ["test@example.com"],
        "PostgreSQL Auto-Scaling: pg-name",
        hash_including(body: array_including(/instance is being upgraded from hobby-2 to standard-2/)),
      )
    end

    it "still sends an email at 90%+ when at max size" do
      server.vm.update(vcpus: 60, cpu_percent_limit: 6000)
      server.vm.vm_storage_volumes.find { !it.boot }.update(size_gib: 4096)
      expect(server.vm.sshable).to receive(:_cmd).with("df --output=pcent /dat | tail -n 1").and_return("  92%\n")

      postgres_resource.handle_storage_auto_scale

      expect(Util).to have_received(:send_email).with(
        ["test@example.com"],
        "PostgreSQL Auto-Scaling: pg-name",
        hash_including(body: array_including(/However, your database has already reached the maximum available storage size./)),
      )
    end

    it "sends warning at 80-89% when canceled" do
      postgres_resource.incr_storage_auto_scale_canceled
      expect(server.vm.sshable).to receive(:_cmd).with("df --output=pcent /dat | tail -n 1").and_return("  85%\n")

      postgres_resource.handle_storage_auto_scale

      expect(Util).to have_received(:send_email).with(
        ["test@example.com"],
        "PostgreSQL Storage Warning: pg-name at 85% capacity",
        hash_including(body: array_including(/you previously canceled auto-scaling/)),
      )
    end

    it "does not update targets at 90%+ when canceled but still sends email" do
      postgres_resource.incr_storage_auto_scale_canceled
      expect(server.vm.sshable).to receive(:_cmd).with("df --output=pcent /dat | tail -n 1").and_return("  92%\n")

      postgres_resource.handle_storage_auto_scale

      expect(postgres_resource.reload.target_storage_size_gib).to eq(64)
      expect(Util).to have_received(:send_email).with(
        ["test@example.com"],
        "PostgreSQL Auto-Scaling: pg-name",
        hash_including(body: array_including(/you previously canceled auto-scaling/)),
      )
    end

    it "updates read replicas alongside the primary when auto-scaling" do
      read_replica = described_class.create(
        name: "pg-replica", superuser_password: "dummy-password", ha_type: "none",
        target_version: "17", location_id:, project_id: project.id, user_config: {},
        pgbouncer_user_config: {}, target_vm_size: "standard-2", target_storage_size_gib: 64,
        parent_id: postgres_resource.id,
      )

      expect(server.vm.sshable).to receive(:_cmd).with("df --output=pcent /dat | tail -n 1").and_return("  92%\n")

      postgres_resource.handle_storage_auto_scale

      expect(read_replica.reload.target_vm_size).to eq("standard-2")
      expect(read_replica.reload.target_storage_size_gib).to eq(128)
    end
  end

  describe "#send_storage_auto_scale_warning_email" do
    before do
      Account.create(email: "user@example.com").add_project(project)
      allow(Util).to receive(:send_email)
      server
    end

    let(:vm) { create_hosted_vm(project, private_subnet, "pg-vm-email") }
    let(:server) {
      PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm.id,
        is_representative: true, synchronization_status: "ready", timeline_access: "push", version: "17")
    }

    it "includes vm upgrade info when target size differs" do
      next_option = {"size" => "standard-4", "storage_size" => 256}
      postgres_resource.send_storage_auto_scale_warning_notification(85, next_option, nil)

      expect(Util).to have_received(:send_email) do |_recipients, _subject, **kwargs|
        expect(kwargs[:body].join("\n")).to include("instance will also be upgraded")
      end
    end

    it "includes read replica info when read replicas exist" do
      described_class.create(
        name: "pg-rr", superuser_password: "dummy-password", ha_type: "none",
        target_version: "17", location_id:, project_id: project.id, user_config: {},
        pgbouncer_user_config: {}, target_vm_size: "standard-2", target_storage_size_gib: 64,
        parent_id: postgres_resource.id,
      )

      next_option = {"size" => "standard-2", "storage_size" => 128}
      postgres_resource.send_storage_auto_scale_warning_notification(85, next_option, nil)

      expect(Util).to have_received(:send_email) do |_recipients, _subject, **kwargs|
        expect(kwargs[:body].join("\n")).to include("read replica(s)")
      end
    end
  end

  describe "#send_storage_auto_scale_started_email" do
    before do
      Account.create(email: "user@example.com").add_project(project)
      allow(Util).to receive(:send_email)
      server
    end

    let(:vm) { create_hosted_vm(project, private_subnet, "pg-vm-started-email") }
    let(:server) {
      PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm.id,
        is_representative: true, synchronization_status: "ready", timeline_access: "push", version: "17")
    }

    it "includes vm upgrade info when target size differs" do
      next_option = {"size" => "standard-4", "storage_size" => 256}
      postgres_resource.send_storage_auto_scale_started_notification(92, next_option, nil)

      expect(Util).to have_received(:send_email) do |_recipients, _subject, **kwargs|
        expect(kwargs[:body].join("\n")).to include("instance is being upgraded")
      end
    end

    it "includes quota_insufficient info" do
      postgres_resource.send_storage_auto_scale_started_notification(92, nil, :quota_insufficient)

      expect(Util).to have_received(:send_email) do |_recipients, _subject, **kwargs|
        expect(kwargs[:body].join("\n")).to include("sufficient quota")
      end
    end
  end

  describe "#send_storage_auto_scale_canceled_email" do
    before do
      account = Account.create(email: "user@example.com")
      account.add_project(project)
      AccessControlEntry.create(project_id: project.id, subject_id: account.id, action_id: ActionType::NAME_MAP["Postgres:view"])
      account_with_no_access = Account.create(email: "user2@example.com")
      account_with_no_access.add_project(project)
      allow(Util).to receive(:send_email)
      server
    end

    let(:vm) { create_hosted_vm(project, private_subnet, "pg-vm-canceled-email") }
    let(:server) {
      PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm.id,
        is_representative: true, synchronization_status: "ready", timeline_access: "push", version: "17")
    }

    it "sends email with canceled info including current storage and instance size" do
      postgres_resource.send_storage_auto_scale_canceled_notification

      expect(Util).to have_received(:send_email).with(
        ["user@example.com"],
        "PostgreSQL Auto-Scaling Canceled: pg-name",
        hash_including(
          greeting: "Hello,",
          body: array_including(/has been canceled as requested/),
        ),
      )
    end
  end

  describe "#send_failover_notification" do
    before do
      account = Account.create(email: "user@example.com")
      account.add_project(project)
      AccessControlEntry.create(project_id: project.id, subject_id: account.id, action_id: ActionType::NAME_MAP["Postgres:view"])
      account_with_no_access = Account.create(email: "user2@example.com")
      account_with_no_access.add_project(project)
      allow(Config).to receive(:postgres_notification_email).and_return("pg-notifications@example.com")
      allow(Util).to receive(:send_email)
    end

    it "tells accounts with access that a planned promotion briefly interrupts connections" do
      postgres_resource.send_failover_notification(mode: "planned")

      expect(Util).to have_received(:send_email).with(
        ["user@example.com"],
        "PostgreSQL Planned Maintenance: pg-name",
        hash_including(
          bcc: "pg-notifications@example.com",
          greeting: "Hello,",
          button_title: "View Database",
          button_link: "#{Config.base_url}#{project.path}#{postgres_resource.path}",
          body: array_including(
            /part of maintenance or a configuration change/,
            /Connections were briefly interrupted/,
          ),
        ),
      )
    end

    it "does not send an email for any promotion in staging" do
      allow(Config).to receive_messages(staging: true, postgres_unplanned_failover_notification_enabled: true)
      postgres_resource.send_failover_notification(mode: "planned")
      postgres_resource.send_failover_notification(mode: "unplanned")

      expect(Util).not_to have_received(:send_email)
    end

    it "does not send an email for an unplanned promotion unless enabled" do
      postgres_resource.send_failover_notification(mode: "unplanned")

      expect(Util).not_to have_received(:send_email)
    end

    it "tells accounts with access that an unplanned promotion follows an unavailable primary when enabled" do
      allow(Config).to receive(:postgres_unplanned_failover_notification_enabled).and_return(true)
      postgres_resource.send_failover_notification(mode: "unplanned")

      expect(Util).to have_received(:send_email).with(
        ["user@example.com"],
        "PostgreSQL Failover: pg-name",
        hash_including(
          body: array_including(/primary server became unavailable/),
        ),
      )
    end
  end

  describe "#can_cancel_storage_auto_scale?" do
    it "returns false if canceled semaphore is already set or 90% action is not set" do
      # Neither set
      expect(postgres_resource.can_cancel_storage_auto_scale?).to be false

      # 90% set but canceled also set
      postgres_resource.incr_storage_auto_scale_action_performed_90
      postgres_resource.incr_storage_auto_scale_canceled
      expect(postgres_resource.can_cancel_storage_auto_scale?).to be false
    end

    it "returns false if no converge strand exists" do
      postgres_resource.incr_storage_auto_scale_action_performed_90
      expect(postgres_resource.can_cancel_storage_auto_scale?).to be false
    end

    it "returns false if converge strand label is not in allowed list" do
      postgres_resource.incr_storage_auto_scale_action_performed_90
      Strand.create(
        prog: "Postgres::ConvergePostgresResource",
        label: "recycle_representative_server",
        parent_id: postgres_resource.strand.id,
      )
      expect(postgres_resource.can_cancel_storage_auto_scale?).to be false
    end

    it "returns true when 90% action is set, not canceled, and converge strand is in an early label" do
      postgres_resource.incr_storage_auto_scale_action_performed_90
      %w[start provision_servers wait_servers_to_be_ready wait_for_maintenance_window].freeze.each do |label|
        Strand.dataset.where(prog: "Postgres::ConvergePostgresResource").destroy
        Strand.create(
          prog: "Postgres::ConvergePostgresResource",
          label:,
          parent_id: postgres_resource.strand.id,
        )
        expect(postgres_resource.can_cancel_storage_auto_scale?).to be(true), "expected true for label #{label}"
      end
    end
  end

  describe "#cancel_storage_auto_scale" do
    let(:vm) { create_hosted_vm(project, private_subnet, "pg-vm-cancel") }
    let(:server) {
      PostgresServer.create(timeline:, resource_id: postgres_resource.id, vm_id: vm.id,
        is_representative: true, synchronization_status: "ready", timeline_access: "push", version: "17")
    }

    before do
      VmStorageVolume.create(vm:, boot: false, size_gib: 64, disk_index: 1)
      server
      account = Account.create(email: "user@example.com")
      account.add_project(project)
      AccessControlEntry.create(project_id: project.id, subject_id: account.id, action_id: ActionType::NAME_MAP["Postgres:view"])
      account_with_no_access = Account.create(email: "user2@example.com")
      account_with_no_access.add_project(project)
      allow(Util).to receive(:send_email)
    end

    it "returns false if advisory lock cannot be acquired" do
      postgres_resource.incr_storage_auto_scale_action_performed_90
      Strand.create(prog: "Postgres::ConvergePostgresResource", label: "start", parent_id: postgres_resource.strand.id)

      expect(DB).to receive(:get).with(Sequel.function(:pg_try_advisory_xact_lock, postgres_resource.storage_auto_scale_lock_key)).and_return(false)
      expect(postgres_resource.cancel_storage_auto_scale).to be false
    end

    it "returns false if can_cancel_storage_auto_scale? is false" do
      # 90% action not set, so can_cancel returns false
      expect(postgres_resource.cancel_storage_auto_scale).to be false
    end

    it "resets targets, sets semaphore, creates page, sends email and returns true on success" do
      postgres_resource.update(target_vm_size: "standard-4", target_storage_size_gib: 256)
      postgres_resource.incr_storage_auto_scale_action_performed_90
      Strand.create(prog: "Postgres::ConvergePostgresResource", label: "provision_servers", parent_id: postgres_resource.strand.id)

      result = postgres_resource.cancel_storage_auto_scale

      expect(result).to be true
      postgres_resource.reload
      expect(postgres_resource.target_vm_size).to eq("standard-2")
      expect(postgres_resource.target_storage_size_gib).to eq(64)
      expect(postgres_resource.storage_auto_scale_canceled_set?).to be true
      page = Page.from_tag_parts("PGStorageAutoScaleCanceled", postgres_resource.id)
      expect(page.resource_id).to eq(postgres_resource.id)
      expect(page.severity).to eq("info")
      expect(Util).to have_received(:send_email).with(
        ["user@example.com"],
        "PostgreSQL Auto-Scaling Canceled: pg-name",
        hash_including(greeting: "Hello,"),
      )
    end

    it "also resets read replica targets on success" do
      read_replica = described_class.create(
        name: "pg-rr-cancel", superuser_password: "dummy", ha_type: "none",
        target_version: "17", location_id:, project_id: project.id, user_config: {},
        pgbouncer_user_config: {}, target_vm_size: "standard-4", target_storage_size_gib: 256,
        parent_id: postgres_resource.id,
      )
      postgres_resource.update(target_vm_size: "standard-4", target_storage_size_gib: 256)
      postgres_resource.incr_storage_auto_scale_action_performed_90
      Strand.create(prog: "Postgres::ConvergePostgresResource", label: "start", parent_id: postgres_resource.strand.id)

      postgres_resource.cancel_storage_auto_scale

      expect(read_replica.reload.target_vm_size).to eq("standard-2")
      expect(read_replica.reload.target_storage_size_gib).to eq(64)
    end
  end

  describe ".postgres_locations" do
    it "includes gcp-us-central1 when project has it in visible_postgres_locations" do
      project.set_ff_visible_postgres_locations(["gcp-us-central1"])
      names = described_class.postgres_locations(project).map(&:name)
      expect(names).to include("gcp-us-central1")
    end

    it "excludes gcp-us-central1 when project has no visible_postgres_locations flag" do
      expect(project.get_ff_visible_postgres_locations).to be_nil
      names = described_class.postgres_locations(project).map(&:name)
      expect(names).not_to include("gcp-us-central1")
    end

    it "excludes gcp-us-central1 when project's visible_postgres_locations is []" do
      project.set_ff_visible_postgres_locations([])
      names = described_class.postgres_locations(project).map(&:name)
      expect(names).not_to include("gcp-us-central1")
    end

    it "includes AWS public regions regardless of visible_postgres_locations" do
      names = described_class.postgres_locations(project).map(&:name)
      expect(names).to include("us-east-1", "us-west-2")
    end

    it "still appends project's own BYOC locations" do
      byoc = Location.create(name: "p-byoc", display_name: "p-byoc", ui_name: "p-byoc", visible: false, provider: "aws", project_id: project.id)
      expect(described_class.postgres_locations(project)).to include(byoc)
    end
  end

  describe ".generate_postgres_options" do
    let(:gcp_location) {
      Location.create(name: "gcp-us-central1", provider: "gcp", display_name: "us-central1", ui_name: "Iowa, US (GCP)", visible: false)
    }

    def gcp_family_names(project, location: gcp_location)
      option_tree, parents = described_class.generate_postgres_options(project, location: [location])
      OptionTreeGenerator.generate_allowed_options("family", option_tree, parents).map { it["family"] }.uniq
    end

    it "allows GCP families for GCP locations" do
      family_names = gcp_family_names(project)

      expect(family_names).to include("c4a-standard-lssd", "c4a-highmem-lssd")
      expect(family_names).not_to include("standard")
      expect(family_names).not_to include("hobby")
      expect(family_names).not_to include("m8gd")
    end

    it "hides a flag-gated GCP family until the project enables it" do
      expect(gcp_family_names(project)).not_to include("z3-highmem-highlssd")

      project.set_ff_enable_z3_highmem_highlssd(true)
      expect(gcp_family_names(project)).to include("z3-highmem-highlssd")
    end

    it "lets a project opt out of a default-enabled GCP family" do
      project.set_ff_enable_c4a_standard_lssd(false)

      family_names = gcp_family_names(project)
      expect(family_names).not_to include("c4a-standard-lssd")
      expect(family_names).to include("c4a-highmem-lssd")
    end

    it "does not offer a family in a location GCE does not have it in" do
      west3 = Location.create(name: "gcp-europe-west3", provider: "gcp", display_name: "europe-west3", ui_name: "Frankfurt, DE (GCP)", visible: false)
      project.set_ff_enable_c4d_standard_lssd(true)

      expect(gcp_family_names(project, location: west3)).not_to include("c4d-standard-lssd")
      expect(gcp_family_names(project)).to include("c4d-standard-lssd")
    end

    it "allows metal families for metal locations" do
      option_tree, parents = described_class.generate_postgres_options(project, location: [location])
      allowed_families = OptionTreeGenerator.generate_allowed_options("family", option_tree, parents)
      family_names = allowed_families.map { it["family"] }.uniq

      expect(family_names).to include("standard", "hobby")
      Option::GCP_FAMILY_OPTIONS.each do |family|
        expect(family_names).not_to include(family)
      end
    end

    it "provides fixed storage sizes for GCP families" do
      option_tree, parents = described_class.generate_postgres_options(project, location: [gcp_location])
      allowed_storage = OptionTreeGenerator.generate_allowed_options("storage_size", option_tree, parents)

      c4a_8_options = allowed_storage.select { it["size"] == "c4a-standard-lssd-8" }
      expect(c4a_8_options.map { it["storage_size"] }).to eq([750])

      c4a_highmem_72_options = allowed_storage.select { it["size"] == "c4a-highmem-lssd-72" }
      expect(c4a_highmem_72_options.map { it["storage_size"] }).to eq([6000])
    end

    it "offers the two storage rungs of an n2d size" do
      project.set_ff_enable_n2d_highmem(true)
      option_tree, parents = described_class.generate_postgres_options(project, location: [gcp_location])
      allowed_storage = OptionTreeGenerator.generate_allowed_options("storage_size", option_tree, parents)

      n2d_8_options = allowed_storage.select { it["size"] == "n2d-highmem-8" }
      expect(n2d_8_options.map { it["storage_size"] }).to eq([3000, 6000])
      expect(allowed_storage.map { it["size"] }).not_to include("n2d-standard-8")
    end

    describe "AWS 48xlarge sizes" do
      let(:aws_location) {
        Location.create(name: "us-east-2", provider: "aws", display_name: "aws-us-east-2", ui_name: "Ohio, US (AWS)", visible: true)
      }

      def aws_sizes(project)
        option_tree, parents = described_class.generate_postgres_options(project, location: [aws_location])
        OptionTreeGenerator.generate_allowed_options("size", option_tree, parents).map { it["size"] }.uniq
      end

      it "hides 48xlarge sizes for every family until the project enables the flag" do
        project.set_ff_enable_i8ge(true)

        sizes = aws_sizes(project)
        expect(sizes).to include("i8g.24xlarge", "i8ge.24xlarge")
        expect(sizes).not_to include("i8g.48xlarge", "i8ge.48xlarge")
        expect(sizes.grep(/48xlarge/)).to be_empty
      end

      it "offers 48xlarge sizes for enabled families once the project enables the flag" do
        project.set_ff_enable_aws_48xlarge(true)
        project.set_ff_enable_i8ge(true)

        sizes = aws_sizes(project)
        expect(sizes).to include("i8g.48xlarge", "i8ge.48xlarge")
        expect(sizes).not_to include("i7i.48xlarge", "i7ie.48xlarge")
      end

      it "offers the 192 vCPU storage size for 48xlarge sizes" do
        project.set_ff_enable_aws_48xlarge(true)
        project.set_ff_enable_i8ge(true)
        option_tree, parents = described_class.generate_postgres_options(project, location: [aws_location])
        allowed_storage = OptionTreeGenerator.generate_allowed_options("storage_size", option_tree, parents)

        expect(allowed_storage.select { it["size"] == "i8g.48xlarge" }.map { it["storage_size"] }).to eq([45000])
        expect(allowed_storage.select { it["size"] == "i8ge.48xlarge" }.map { it["storage_size"] }).to eq([120000])
      end
    end
  end

  describe "#setup_log_aggregation" do
    let(:pg_svc_prj) { Project.create(name: "pg-svc-project") }

    before do
      allow(Config).to receive(:postgres_service_project_id).and_return(pg_svc_prj.id)
    end

    it "is a noop if parseable is not available" do
      postgres_resource.setup_log_aggregation
      expect(postgres_resource.parseable_password).to be_nil
    end

    it "sets up log aggregation if parseable is available" do
      client = instance_double(Parseable::Client)
      expect(ParseableResource).to receive(:client_for_project).and_return(client)
      expect(client).to receive_messages(create_stream: "test-stream", create_role: "test-role", create_user: "test-parseable-pass")
      expect(client).to receive(:set_retention).with(stream_name: postgres_resource.ubid, duration_days: ParseableResource::LOG_RETENTION_DAYS)
      postgres_resource.setup_log_aggregation
      expect(postgres_resource.parseable_password).to eq("test-parseable-pass")
    end
  end

  it "without_private_link_service excludes resources that already have one" do
    postgres_resource.update(private_subnet_id: private_subnet.id)
    expect(described_class.without_private_link_service.select_map(:id)).to eq [postgres_resource.id]

    PrivateLinkService.create(name: "pl", project_id: project.id, location_id:, private_subnet_id: private_subnet.id, postgres_resource_id: postgres_resource.id)
    expect(described_class.without_private_link_service).to be_empty
  end
end
