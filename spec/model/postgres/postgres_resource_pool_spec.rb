# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe PostgresResourcePool do
  let(:project) { Project.create(name: "pool-project") }
  let(:pool) { create_postgres_resource_pool(project:) }
  let(:pick_args) { {target_storage_size_gib: 118, target_image_family: Config.postgres_default_image_family} }

  before do
    allow(Config).to receive(:postgres_service_project_id).and_return(Project.create(name: "postgres-service").id)
  end

  it "does not wake the pool strand outside wait" do
    pool.strand.update(label: "wait_resources_destroy", schedule: Time.now + 3600)
    pool.schedule_strand
    expect(pool.strand.reload.schedule).to be > Time.now
  end

  it "formats a display name and cleans up access control entries on destroy" do
    expect(pool.name).to eq("us-east-1 m8gd.large v17")
    account = create_account
    project.add_account(account)
    AccessControlEntry.create(project_id: project.id, subject_id: account.id, action_id: ActionType::NAME_MAP["PostgresPool:view"], object_id: pool.id)

    pool.destroy
    expect(AccessControlEntry.where(object_id: pool.id).all).to be_empty
  end

  describe "#ready_resources_dataset" do
    let(:pg) { create_pooled_postgres_resource(pool) }

    before { pg }

    it "includes a resource only while its strand is in wait" do
      expect(pool.ready_resources_dataset.select_map(:id)).to eq([pg.id])
      pg.strand.update(label: "wait_servers")
      expect(pool.ready_resources_dataset.all).to be_empty
    end

    it "excludes a resource that converges" do
      Strand.create(prog: "Postgres::ConvergePostgresResource", label: "start", parent_id: pg.id, stack: [{"subject_id" => pg.id}])
      expect(pool.ready_resources_dataset.all).to be_empty
    end

    it "excludes a resource whose representative server is not in wait" do
      pg.representative_server.strand.update(label: "configure")
      expect(pool.ready_resources_dataset.all).to be_empty
    end
  end

  describe "#pick_resource" do
    it "returns the oldest ready resource" do
      newer = create_pooled_postgres_resource(pool)
      older = create_pooled_postgres_resource(pool)
      older.update(created_at: Time.now - 3600)
      create_pooled_postgres_resource(pool, ready: false)

      expect(pool.pick_resource(**pick_args).id).to eq(older.id)
      older.update(pool_id: nil)
      expect(pool.pick_resource(**pick_args).id).to eq(newer.id)
    end

    it "does not return a resource with a different storage size or image family" do
      create_pooled_postgres_resource(pool)
      expect(pool.pick_resource(**pick_args, target_storage_size_gib: 237)).to be_nil
      expect(pool.pick_resource(**pick_args, target_image_family: "ubuntu-2204")).to be_nil
    end

    it "does not return a resource that was resized while pooled" do
      pg = create_pooled_postgres_resource(pool)
      pg.update(target_vm_size: "r8gd.large")
      pg.representative_server.vm.update(family: "r8gd", memory_gib: 16)
      expect(pg.reload.needs_convergence?).to be false
      expect(pool.pick_resource(**pick_args)).to be_nil
    end

    it "does not return a resource that was upgraded while pooled" do
      pg = create_pooled_postgres_resource(pool)
      pg.update(target_version: "18")
      pg.representative_server.update(version: "18")
      expect(pg.reload.needs_convergence?).to be false
      expect(pool.pick_resource(**pick_args)).to be_nil
    end

    it "does not return a resource with a changed user config" do
      create_pooled_postgres_resource(pool).update(user_config: {"max_connections" => "200"})
      expect(pool.pick_resource(**pick_args)).to be_nil
    end

    it "skips resources that need convergence or have no customer firewall" do
      older = create_pooled_postgres_resource(pool)
      older.update(created_at: Time.now - 3600)
      older.representative_server.incr_recycle
      create_pooled_postgres_resource(pool).customer_firewall.destroy
      expect(pool.pick_resource(**pick_args)).to be_nil

      newer = create_pooled_postgres_resource(pool)
      expect(pool.pick_resource(**pick_args).id).to eq(newer.id)
    end

    it "rechecks destruction semaphores after locking the resource" do
      destroying = create_pooled_postgres_resource(pool)
      destroying.update(created_at: Time.now - 3600)
      destroying.incr_destroy
      allow(pool).to receive(:ready_resources_dataset).and_return(pool.postgres_resources_dataset)

      newer = create_pooled_postgres_resource(pool)
      expect(pool.pick_resource(**pick_args).id).to eq(newer.id)
    end
  end
end
