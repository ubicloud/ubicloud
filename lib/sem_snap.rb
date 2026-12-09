# frozen_string_literal: true

class SemSnap
  EXTANT_DEFAULT = lambda { |h, k| h[k.intern] = [] }

  def initialize(strand, deferred: false)
    @deferred = deferred
    @strand_id = strand_id = strand.id
    @extant = Hash.new(&EXTANT_DEFAULT)
    @defer_delete = []

    strand_values = strand.values
    semaphores = if strand_values.has_key?(:semaphore_data)
      if (data = strand_values.delete(:semaphore_data))
        data.split(" ").map do |name|
          id = name.slice!(0, 36)
          Semaphore.call(id:, name:, strand_id:)
        end
      else
        [].freeze
      end
    else
      Semaphore.where(strand_id:)
    end

    semaphores.each do |sem|
      add_semaphore_instance_to_snapshot(sem)
    end
  end

  def self.use(strand)
    new(strand, deferred: true).use do |snap|
      yield snap
    end
  end

  def use
    yield self
  rescue Sequel::DatabaseError => ex
    raise
  ensure
    apply unless ex
  end

  def set_at(name)
    if @extant.include?(name)
      Semaphore.set_at(@extant[name].min)
    end
  end

  def set?(name)
    name = name.intern
    @extant.include?(name)
  end

  def decr(name)
    name = name.intern
    ids = @extant.delete(name)
    return unless ids && ids.length > 0

    @defer_delete.concat(ids)
    apply unless @deferred
  end

  def incr(name)
    # Don't wake the current strand again over a semaphore increment
    # mid-run: the prog's own nap or other flow control is
    # authoritative.
    if (semaphore = Semaphore.incr(@strand_id, name, wake: false))
      add_semaphore_instance_to_snapshot(Semaphore.with_pk(semaphore))
    end
  end

  def apply
    return if @defer_delete.empty?

    Semaphore.where(strand_id: @strand_id, id: @defer_delete).delete
    @defer_delete.clear
  end

  private

  def add_semaphore_instance_to_snapshot(sem)
    @extant[sem.name.intern] << sem.id
  end
end
