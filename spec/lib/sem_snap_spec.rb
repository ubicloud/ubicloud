# frozen_string_literal: true

RSpec.describe SemSnap do
  let(:st) { Strand.create(prog: "Test", label: "start") }

  it "can decrement semaphores" do
    described_class.use(st) do |snap|
      expect {
        snap.incr(:test)
      }.to change { snap.set?(:test) }.from(false).to(true)

      # Use `#all` throughout for better error message printing, even
      # if not required for test constrints.
      expect(Semaphore.where(strand_id: st.id).all).not_to be_empty

      expect {
        snap.decr(:test)
      }.to change { snap.set?(:test) }.from(true).to(false)

      # Extra decrs are a no-op
      expect { snap.decr(:test) }.not_to raise_error

      # Deletions are deferred until block completion to reduce
      # time the records spend locked.
      expect(Semaphore.where(strand_id: st.id).all).not_to be_empty
    end

    expect(Semaphore.where(strand_id: st.id).all).to be_empty
  end

  it "applies deferred deletions if block raises a non-database error" do
    described_class.new(st).incr(:test)

    expect {
      described_class.use(st) do |snap|
        snap.decr(:test)
        raise "test error"
      end
    }.to raise_error(RuntimeError, "test error")

    expect(Semaphore.where(strand_id: st.id).all).to be_empty
  end

  it "does not apply deferred deletions if block raises a database error" do
    described_class.new(st).incr(:test)

    expect {
      DB.transaction(savepoint: true) do
        described_class.use(st) do |snap|
          snap.decr(:test)
          DB.get(Sequel.lit("1/0"))
        end
      end
    }.to raise_error(Sequel::DatabaseError, /division by zero/)

    expect(Semaphore.where(strand_id: st.id).count).to eq 1
  end

  it "operates immediately by default in non-block form" do
    snap = described_class.new(st)
    snap.incr(:test)

    expect { snap.decr(:test) }.to change {
      Semaphore.where(strand_id: st.id).count
    }.from(1).to(0)
  end

  it "reads semaphores at initialization" do
    described_class.new(st).incr(:test)
    expect(described_class.new(st).set?(:test)).to be true
  end

  it ".incr returns nil if strand no longer exists" do
    st.destroy
    snap = described_class.new(st)
    expect(snap.incr(:test)).to be_nil
  end

  it ".sem_at returns nil if called for a non-extent semaphore" do
    expect(described_class.new(st).set_at(:test)).to be_nil
  end

  it ".sem_at returns time earliest semaphore was created" do
    snap = described_class.new(st)
    snap.incr(:test)
    t = Time.now - 65
    sem = Semaphore.create(name: "test", strand_id: st.id) do |sem|
      sem.id = UBID.generate_from_time(UBID::TYPE_SEMAPHORE, t).to_uuid
    end
    snap.send(:add_semaphore_instance_to_snapshot, sem)
    expect(described_class.new(st).set_at(:test)).to be_within(1).of(t)
  end

  describe "when strand has semaphore data loaded by Strand#take_lease_and_reload" do
    def snap_after_lease
      snap = nil
      st.take_lease_and_reload do
        values = st.values
        expect(values).to have_key(:semaphore_data)
        snap = described_class.new(st)
        expect(values).not_to have_key(:semaphore_data)
      end
      snap
    end

    it "handles case with no semaphores" do
      snap = snap_after_lease
      expect(snap.instance_variable_get(:@extant)).to eq({})
      expect(snap.set?(:test)).to be false
    end

    it "handles case with a single semaphore" do
      sem = Semaphore.create(strand_id: st.id, name: "test")
      snap = snap_after_lease
      expect(snap.instance_variable_get(:@extant)).to eq(test: [sem.id])
      expect(snap.set?(:test)).to be true

      expect { snap.decr(:test) }.to change { Semaphore.where(strand_id: st.id).count }.from(1).to(0)
    end

    it "handles case with multiple semaphores" do
      sem1 = Semaphore.create(strand_id: st.id, name: "test")
      sem2 = Semaphore.create(strand_id: st.id, name: "test")
      sem3 = Semaphore.create(strand_id: st.id, name: "other_test")
      snap = snap_after_lease
      extant = snap.instance_variable_get(:@extant)
      expect(extant.keys).to contain_exactly(:test, :other_test)
      expect(extant[:test]).to contain_exactly(sem1.id, sem2.id)
      expect(extant[:other_test]).to eq [sem3.id]
      expect(snap.set?(:test)).to be true
      expect(snap.set?(:other_test)).to be true
      expect(snap.set?(:missing)).to be false

      expect { snap.decr(:test) }.to change { Semaphore.where(strand_id: st.id).select_order_map(:name) }.from(%w[other_test test test]).to(%w[other_test])
    end
  end
end
