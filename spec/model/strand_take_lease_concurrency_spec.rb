# frozen_string_literal: true

require_relative "spec_helper"

# stub_const doesn't work in frozen test mode
return if Config.frozen_test?

# Strand::TAKE_LEASE loads the strand's semaphores in the same statement
# that takes the lease. If another process runs the strand after that
# statement's snapshot is taken but before it locks the strand row,
# PostgreSQL (in READ COMMITTED) rechecks and updates the latest version of
# the strand row, while the semaphore subquery still sees the older
# snapshot. TAKE_LEASE must not take the lease in that case.
#
# This needs two real DB connections, so it opts out of the wrapping
# rollback-only transaction and cleans up its own committed rows.
RSpec.describe Strand, :no_db_transaction do
  let(:advisory_lock_key) { 8675309 }
  let(:st) { described_class.create(prog: "Test", label: "start") }

  before do
    @skip_leaked_thread_check = true
  end

  after do
    Semaphore.where(strand_id: st.id).delete(force: true)
    described_class.where(id: st.id).delete(force: true)
  end

  it "does not take the lease with stale semaphores if strand is run after the take lease query snapshot" do
    take_lease = described_class::TAKE_LEASE

    # Have the take lease query block on an advisory lock held by this
    # thread, after the query's snapshot is taken but before it locks the
    # strand row.
    blocking_sql = take_lease.sql(st.id)
      .gsub(/\$\d+/) { DB.literal(st.id) }
      .sub("FOR NO KEY UPDATE SKIP LOCKED", "AND pg_advisory_xact_lock(#{advisory_lock_key}) IS NOT NULL FOR NO KEY UPDATE SKIP LOCKED")
    expect(blocking_sql).to include("pg_advisory_xact_lock")
    blocking_take_lease = Object.new
    blocking_take_lease.define_singleton_method(:first) do |*args|
      if Thread.current[:block_take_lease]
        DB.fetch(blocking_sql.freeze).first
      else
        take_lease.first(*args)
      end
    end
    stub_const("Strand::TAKE_LEASE", blocking_take_lease)

    thread = blocked_result = blocked_semaphore_data = nil
    DB.synchronize do
      DB.get(Sequel.function(:pg_advisory_lock, advisory_lock_key))
      begin
        thread = Thread.new do
          Thread.current[:block_take_lease] = true
          blocked_strand = described_class[st.id]
          blocked_result = blocked_strand.take_lease_and_reload do
            blocked_semaphore_data = blocked_strand.values[:semaphore_data]
            :ran
          end
        end

        waiting_ds = DB[:pg_locks].where(locktype: "advisory", objid: advisory_lock_key, granted: false)
        deadline = Time.now + 10
        sleep 0.01 until waiting_ds.count > 0 || Time.now > deadline
        expect(waiting_ds.count).to eq 1

        # Another respirate process runs the strand to completion while the
        # take lease query above is blocked.
        other_strand = described_class[st.id]
        expect(other_strand.take_lease_and_reload {
          Semaphore.create(strand_id: st.id, name: "test")
          other_strand.update(label: "napper")
          :ran
        }).to eq :ran
      ensure
        DB.get(Sequel.function(:pg_advisory_unlock, advisory_lock_key))
      end
    end
    thread.join(10)

    # Without the protection in TAKE_LEASE, this takes the lease, sees the
    # updated label, but semaphore_data is nil (stale).
    expect([blocked_result, blocked_semaphore_data]).to eq [false, nil]

    # The strand can be leased normally afterward, with current semaphores.
    expect(st.take_lease_and_reload { [st.label, SemSnap.new(st).set?(:test)] }).to eq ["napper", true]
  end
end
