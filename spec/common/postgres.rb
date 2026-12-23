# frozen_string_literal: true

module PostgresTestHelpers
  def create_postgres_timeline(location_id:)
    t = PostgresTimeline.create(location_id:, access_key: "dummy-access-key", secret_key: "dummy-secret-key")
    Strand.create_with_id(t, prog: "Postgres::PostgresTimelineNexus", label: "start")
    t
  end

  def create_postgres_resource(project:, location_id:)
    pg = PostgresResource.create(
      location_id:,
      project:,
      name: "pg-test-#{SecureRandom.hex(4)}",
      target_vm_size: "standard-2",
      target_storage_size_gib: 64,
      target_version: PostgresResource.default_version,
      ha_type: "none",
      parent_id: nil,
      restore_target: nil,
      user_config: {},
      pgbouncer_user_config: {},
      superuser_password: "dummy-password",
      root_cert_1: "root_cert_1",
      root_cert_2: "root_cert_2",
      server_cert: "server_cert",
      server_cert_key: "server_cert_key",
      client_root_cert_1: "client_root_cert_1",
      client_root_cert_2: "client_root_cert_2",
      client_cert: "client_cert",
      client_cert_key: "client_cert_key",
    )
    Strand.create_with_id(pg, prog: "Postgres::PostgresResourceNexus", label: "start")
    pg
  end

  def create_postgres_server(
    resource:,
    timeline: create_postgres_timeline(location_id: resource.location_id),
    is_representative: true,
    timeline_access: is_representative ? "push" : "fetch"
  )
    vm = Prog::Vm::Nexus.assemble_with_sshable(resource.project_id, location_id: resource.location_id).subject
    VmStorageVolume.create(vm_id: vm.id, size_gib: resource.target_storage_size_gib, boot: false, disk_index: 1)

    ip_rand = SecureRandom.random_number(0xFFFFFF)
    AssignedVmAddress.create(dst_vm_id: vm.id, ip: "10.#{(ip_rand >> 16) & 0xFF}.#{(ip_rand >> 8) & 0xFF}.#{ip_rand & 0xFF}/32")
    vm.update(ephemeral_net6: "#{SecureRandom.hex(2)}:#{SecureRandom.hex(2)}:#{SecureRandom.hex(2)}:#{SecureRandom.hex(2)}::/79")

    s = PostgresServer.create(
      timeline:, resource:, vm_id: vm.id,
      is_representative:, synchronization_status: "ready",
      timeline_access:, version: PostgresResource.default_version,
    )
    Strand.create_with_id(s, prog: "Postgres::PostgresServerNexus", label: "start")
    s
  end

  def create_postgres_resource_pool(project:, location_id: Location[name: "us-east-1", project_id: nil].id, size: 1, **)
    LocationAz.find_or_create(location_id:, az: "a") { it.zone_id = "use1-az6" }
    Prog::Postgres::PostgresResourcePoolNexus.assemble(project_id: project.id, location_id:, vm_size: "m8gd.large", version: "17", size:, **).subject
  end

  def create_pooled_postgres_resource(pool, ready: true)
    pg = Prog::Postgres::PostgresResourceNexus.assemble(
      project_id: pool.project_id, location_id: pool.location_id, name: "pool-#{SecureRandom.hex(4)}",
      target_vm_size: pool.vm_size, target_storage_size_gib: 118, target_version: pool.version,
      hostname_version: pool.hostname_version, with_firewall_rules: false, pool_id: pool.id,
    ).subject
    if ready
      pg.strand.update(label: "wait")
      pg.representative_server.strand.update(label: "wait")
    end
    pg
  end
end

RSpec.configure do |config|
  config.include PostgresTestHelpers
end
