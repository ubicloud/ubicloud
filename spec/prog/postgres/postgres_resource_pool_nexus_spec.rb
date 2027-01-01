# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Prog::Postgres::PostgresResourcePoolNexus do
  subject(:nx) { described_class.new(pool.strand) }

  let(:project) { Project.create(name: "pool-project") }
  let(:location) { Location[name: "us-east-1", project_id: nil] }
  let(:pool) { create_postgres_resource_pool(project:, size: 1) }

  before do
    allow(Config).to receive(:postgres_service_project_id).and_return(Project.create(name: "postgres-service").id)
  end

  def destroy_marked_ids
    Semaphore.where(name: "destroy").select_map(:strand_id)
  end

  describe ".assemble" do
    def assemble(**)
      described_class.assemble(project_id: project.id, location_id: location.id, vm_size: "m8gd.large", version: "17", size: 2, **)
    end

    it "creates the pool and its strand" do
      pool = assemble.subject
      expect(pool.values.slice(:project_id, :location_id, :vm_size, :version, :hostname_version, :size)).to eq(
        project_id: project.id, location_id: location.id, vm_size: "m8gd.large", version: "17", hostname_version: "v3", size: 2,
      )
      expect(pool.strand.label).to eq("wait")
    end

    it "creates one pool for each hostname version" do
      assemble
      expect(assemble(hostname_version: "v2").subject.hostname_version).to eq("v2")
      expect { assemble(hostname_version: "v2") }.to raise_error Sequel::ValidationFailed
    end

    it "fails for a missing project or location" do
      expect { assemble(project_id: Project.generate_uuid) }.to raise_error RuntimeError, "No existing project"
      expect { assemble(location_id: Location.generate_uuid) }.to raise_error RuntimeError, "No existing location"
    end

    it "rejects sizes that cannot be pooled" do
      [
        {vm_size: "unknown"},
        {vm_size: "standard-2", location_id: Location::HETZNER_FSN1_ID},
        {vm_size: "c6gd.large"},
      ].each do |args|
        expect { assemble(**args) }.to raise_error Validation::ValidationFailed, "Validation failed for following fields: vm_size"
      end
    end

    it "rejects an unsupported version" do
      expect { assemble(version: "9") }.to raise_error Validation::ValidationFailed, "Validation failed for following fields: version"
    end
  end

  describe "#wait" do
    before do
      project.set_ff_postgres_warm_pool(true)
    end

    it "does nothing while the feature flag is off" do
      project.set_ff_postgres_warm_pool(false)
      excess = create_pooled_postgres_resource(pool, ready: false)
      pool.update(size: 0)
      expect { nx.wait }.to nap(60)
      expect(destroy_marked_ids).to be_empty

      pool.update(size: 2)
      expect { nx.wait }.to nap(60)
      expect(pool.postgres_resources_dataset.select_map(:id)).to eq([excess.id])
    end

    it "creates one pooled resource per run while below size" do
      pool.update(size: 2, hostname_version: "v2")
      expect { nx.wait }.to nap(5)

      pg = pool.postgres_resources.first
      expect(pg.name).to match(/\Apool-[0-9a-f]{16}\z/)
      expect(pg.values.slice(:project_id, :location_id, :target_vm_size, :target_storage_size_gib, :target_version, :hostname_version, :ha_type, :tags)).to eq(
        project_id: project.id, location_id: location.id, target_vm_size: "m8gd.large", target_storage_size_gib: 118,
        target_version: "17", hostname_version: "v2", ha_type: "none", tags: [],
      )
      expect(pg.customer_firewall.firewall_rules).to be_empty

      expect { nx.wait }.to nap(5)
      expect(pool.postgres_resources_dataset.count).to eq(2)
      expect { nx.wait }.to nap(60)
      expect(pool.postgres_resources_dataset.count).to eq(2)
    end

    it "does not create a resource while the maximum number is provisioning" do
      pool.update(size: 5)
      3.times { create_pooled_postgres_resource(pool, ready: false) }
      expect { nx.wait }.to nap(60)
      expect(pool.postgres_resources_dataset.count).to eq(3)

      pool.postgres_resources.first.strand.update(label: "wait")
      pool.postgres_resources.first.representative_server.strand.update(label: "wait")
      expect { nx.wait }.to nap(5)
      expect(pool.postgres_resources_dataset.count).to eq(4)
    end

    it "does not create a resource without quota" do
      ProjectQuota.create(project_id: project.id, quota_id: ProjectQuota.default_quotas["PostgresVCpu"]["id"], value: 1)
      expect { nx.wait }.to nap(60)
      expect(pool.postgres_resources_dataset.all).to be_empty
    end

    it "does not create a resource after the spending cutoff of the project" do
      project.update(cutoff_at: Time.now)
      expect { nx.wait }.to nap(60)
      expect(pool.postgres_resources_dataset.all).to be_empty
    end

    it "destroys excess resources, those not ready first and then the oldest" do
      ready_old = create_pooled_postgres_resource(pool)
      ready_old.update(created_at: Time.now - 3600)
      ready_new = create_pooled_postgres_resource(pool)
      provisioning = create_pooled_postgres_resource(pool, ready: false)

      expect { nx.wait }.to nap(60)
      expect(destroy_marked_ids).to contain_exactly(provisioning.id, ready_old.id)

      expect { nx.wait }.to nap(60)
      expect(destroy_marked_ids).to contain_exactly(provisioning.id, ready_old.id)
      expect(pool.live_resources_dataset.select_map(:id)).to eq([ready_new.id])
    end

    it "destroys one ready resource whose image is not the current one" do
      pool.update(size: 2)
      stale = [create_pooled_postgres_resource(pool), create_pooled_postgres_resource(pool)]
      stale.each { it.representative_server.vm.update(boot_image: "ami-old") }

      expect { nx.wait }.to nap(5)
      expect(destroy_marked_ids.size).to eq(1)
      expect(stale.map(&:id)).to include(destroy_marked_ids.first)
    end

    {
      "size" => {target_vm_size: "r8gd.large"},
      "version" => {target_version: "18"},
      "user config" => {user_config: {"max_connections" => "200"}},
    }.each do |column, values|
      it "destroys a ready resource whose #{column} is not that of the pool" do
        pool.update(size: 2)
        create_pooled_postgres_resource(pool)
        changed = create_pooled_postgres_resource(pool).update(values)

        expect { nx.wait }.to nap(5)
        expect(destroy_marked_ids).to eq([changed.id])
      end
    end

    it "destroys a ready resource without a customer firewall" do
      create_pooled_postgres_resource(pool).customer_firewall.destroy

      expect { nx.wait }.to nap(5)
      expect(destroy_marked_ids.size).to eq(1)
    end

    it "keeps a stale resource while another resource is not ready" do
      pool.update(size: 2)
      create_pooled_postgres_resource(pool).representative_server.vm.update(boot_image: "ami-old")
      create_pooled_postgres_resource(pool, ready: false)

      expect { nx.wait }.to nap(60)
      expect(destroy_marked_ids).to be_empty
    end
  end

  describe "#destroy" do
    it "destroys the pooled resources and waits for them" do
      pg = create_pooled_postgres_resource(pool)
      claimed = create_pooled_postgres_resource(pool)
      claimed.update(pool_id: nil)
      nx.incr_destroy

      expect { nx.destroy }.to hop("wait_resources_destroy")
      expect(destroy_marked_ids).to eq([pg.id])
      expect(Semaphore.where(strand_id: pool.id, name: "destroy").all).to be_empty
    end
  end

  describe "#wait_resources_destroy" do
    it "naps while pooled resources exist" do
      create_pooled_postgres_resource(pool)
      expect { nx.wait_resources_destroy }.to nap(10)
    end

    it "destroys the pool when no resources are left" do
      expect { nx.wait_resources_destroy }.to exit({"msg" => "postgres pool destroyed"})
      expect(pool).not_to exist
    end
  end

  describe "#destroy_resources" do
    it "skips a resource that left the pool" do
      pg = create_pooled_postgres_resource(pool)
      pg.update(pool_id: nil)
      nx.destroy_resources([pg.id])
      expect(destroy_marked_ids).to be_empty
    end
  end
end
