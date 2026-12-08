# frozen_string_literal: true

require_relative "../../model/spec_helper"

RSpec.describe Prog::Postgres::GatewayHostNexus do
  subject(:nx) { described_class.new(strand) }

  let(:project) { Project.create(name: "ember-service") }

  let(:gateway) {
    PostgresGateway.create(location_id: Location::HETZNER_FSN1_ID, hostname_suffix: "ember.test")
  }

  let(:vm_host) {
    id = VmHost.generate_uuid
    Sshable.create_with_id(id, unix_user: "rhizome", host: "198.51.100.7")
    VmHost.create_with_id(id, location_id: Location::HETZNER_FSN1_ID, family: "standard")
  }

  let(:gateway_host) {
    PostgresGatewayHost.create_with_id(vm_host.id, postgres_gateway_id: gateway.id)
  }

  let(:strand) {
    Strand.create_with_id(gateway_host, prog: "Postgres::GatewayHostNexus", label: "wait")
  }

  let(:sshable) { nx.sshable }

  before do
    strand
    allow(Config).to receive_messages(
      ember_service_project_id: project.id,
      postgres_gateway_token_secret: "s3cret",
      postgres_ember_internal_api_url: "https://api.test",
      postgres_gateway_binary_url: "https://example.test/gw.tar.gz",
    )
  end

  describe ".assemble" do
    it "creates a host gateway and its strand" do
      other = VmHost.generate_uuid
      Sshable.create_with_id(other, unix_user: "rhizome", host: "198.51.100.8")
      VmHost.create_with_id(other, location_id: Location::HETZNER_FSN1_ID, family: "standard")
      host = described_class.assemble(gateway.id, other)
      expect(host.postgres_gateway_id).to eq(gateway.id)
      expect(host.id).to eq(other)
      expect(Strand[host.id].label).to eq("start")
    end
  end

  describe "#start" do
    it "registers a deadline and moves to setup" do
      expect(nx).to receive(:register_deadline)
      expect { nx.start }.to hop("setup")
    end
  end

  describe "#setup" do
    it "installs the binary, writes the cert and unit, and starts the service" do
      cert = instance_double(Cert, cert: "CERT", csr_key: OpenSSL::PKey::EC.generate("prime256v1").to_der)
      lb = instance_double(LoadBalancer, active_cert: cert)
      allow(gateway).to receive(:load_balancer).and_return(lb)
      allow(nx).to receive(:postgres_gateway).and_return(gateway)

      expect(sshable).to receive(:cmd).with(/mkdir/, any_args)
      expect(sshable).to receive(:cmd).with(/useradd/)
      expect(sshable).to receive(:cmd).with(/curl .* -o :dir.*gateway.tar.gz/, any_args)
      expect(sshable).to receive(:cmd).with(/tar -xzf/, any_args)
      expect(sshable).to receive(:write_file).with(%r{/wildcard.crt}, "CERT")
      expect(sshable).to receive(:write_file).with(%r{/wildcard.key}, /PRIVATE KEY/)
      expect(sshable).to receive(:cmd).with(/chown/, any_args)
      expect(sshable).to receive(:cmd).with(/chmod 600/, any_args)
      expect(sshable).to receive(:write_file).with("/etc/systemd/system/postgres-gateway.service", /-hostname-suffix ember.test/)
      expect(sshable).to receive(:cmd).with(/daemon-reload/)
      expect(sshable).to receive(:cmd).with(/enable postgres-gateway/)
      expect(sshable).to receive(:cmd).with(/restart postgres-gateway/)

      expect { nx.setup }.to hop("wait_healthy")
    end

    it "naps until the wildcard certificate has been issued" do
      lb = instance_double(LoadBalancer, active_cert: nil)
      allow(gateway).to receive(:load_balancer).and_return(lb)
      allow(nx).to receive(:postgres_gateway).and_return(gateway)
      allow(sshable).to receive(:cmd)
      expect { nx.setup }.to nap(30)
    end
  end

  describe "#wait_healthy" do
    it "publishes the wildcard record and waits once healthy" do
      expect(sshable).to receive(:cmd).with(/health/).and_return('{"ok":true}')
      zone = instance_double(DnsZone)
      allow(gateway).to receive(:dns_zone).and_return(zone)
      allow(nx).to receive(:postgres_gateway).and_return(gateway)
      expect(zone).to receive(:insert_record).with(record_name: "*.ember.test", type: "A", ttl: 10, data: "198.51.100.7")
      expect { nx.wait_healthy }.to hop("wait")
    end

    it "naps while the gateway is not yet healthy" do
      expect(sshable).to receive(:cmd).with(/health/).and_return("")
      expect { nx.wait_healthy }.to nap(5)
    end
  end

  describe "#wait" do
    it "re-runs setup on reconfigure" do
      nx.incr_reconfigure
      expect { nx.wait }.to hop("setup")
    end

    it "hops to destroy when asked" do
      nx.incr_destroy
      expect { nx.wait }.to hop("destroy")
    end

    it "naps otherwise" do
      expect { nx.wait }.to nap(60)
    end
  end

  describe "#destroy" do
    it "removes the record, stops the service, and destroys the row" do
      zone = instance_double(DnsZone)
      allow(gateway).to receive(:dns_zone).and_return(zone)
      allow(nx).to receive(:postgres_gateway).and_return(gateway)
      expect(zone).to receive(:delete_record).with(record_name: "*.ember.test", type: "A", data: "198.51.100.7")
      expect(sshable).to receive(:cmd).with(/stop postgres-gateway/)
      expect { nx.destroy }.to exit({"msg" => "gateway host destroyed"})
    end
  end
end
