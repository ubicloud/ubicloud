# frozen_string_literal: true

require_relative "../model"

require "time"

class Strand < Sequel::Model
  # We need to unrestrict primary key so strand.add_child works in Prog::Base.
  unrestrict_primary_key

  Strand.plugin :defaults_setter, cache: true
  Strand.default_values[:stack] = proc { [{}] }

  LEASE_EXPIRATION = 120
  many_to_one :parent, class: self
  one_to_many :children, key: :parent_id, class: self, remover: nil, clearer: nil
  one_to_many :semaphores

  plugin ResourceMethods
  plugin :update_refresh, columns: [:schedule, :lease]

  dataset_module do
    order :by_schedule, :schedule
  end

  def self.create_with_id(id_or_model_object, **)
    strand = super
    if Sequel::Model === id_or_model_object && UBID.class_for_ubid(id_or_model_object.ubid) == id_or_model_object.class
      strand.instance_variable_set(:@subject, id_or_model_object)
      id_or_model_object.associations[:strand] = strand
    end
    strand
  end

  def subject
    return @subject if defined?(@subject) && @subject != :reload

    @subject = UBID.decode(ubid)
  end

  # Wrapper class used for exceptions raised while running the strand.
  # This is used to ensure that the strand that caused the exception is
  # the strand logged, and any parent strands running the strand through
  # reap are not logged.
  class RunError < StandardError
    attr_reader :strand

    def initialize(strand)
      @strand = strand
      super("")
    end
  end

  # Class raised for internal errors. These aren't wrapped in RunError.
  class InternalError < RuntimeError
  end

  RespirateMetrics = Struct.new(:scheduled, :scan_picked_up, :worker_started, :lease_checked, :lease_acquired, :queue_size, :available_workers, :old_strand, :lease_expired) do
    def scan_delay
      scan_picked_up - scheduled
    end

    def queue_delay
      worker_started - scan_picked_up
    end

    def lease_delay
      lease_checked - worker_started
    end

    def total_delay
      lease_checked - scheduled
    end

    def complete?
      !!(scan_picked_up && worker_started && lease_checked)
    end
  end

  # If the lease time is after this, we must be dealing with an
  # expired lease, since normal lease times are either in the future
  # or 1000 years in the past.
  EXPIRED_LEASE_TIME = Time.utc(2025)

  def respirate_metrics
    lease_expired = lease > EXPIRED_LEASE_TIME
    @respirate_metrics ||= RespirateMetrics.new(scheduled: lease_expired ? lease : schedule, lease_expired:)
  end

  def scan_picked_up!
    respirate_metrics.scan_picked_up = Time.now
  end

  def worker_started!
    respirate_metrics.worker_started = Time.now
  end

  def lease_checked!(affected)
    respirate_metrics.lease_checked = Time.now
    respirate_metrics.lease_acquired = true if affected
  end

  def old_strand!
    respirate_metrics.old_strand = true
  end

  # schedule also is an optimistic concurrency control key for the nap
  # handler's compare-and-set in #unsynchronized_run, which detects a
  # mid-run wake-up only by the stored value having changed.
  #
  # Subtracting a microsecond makes every wake write strictly smaller
  # than the value it read, so the comparison always fails after a
  # wake, at a microsecond's cost to dispatch order.
  #
  # Finally, the LEAST expression prevents starvation: overwriting an
  # old schedule with now() would demote an overdue strand in dispatch
  # priority, e.g. when strand handling is running behind.
  SCHEDULE_NO_LATER_THAN_NOW = Sequel.function(:least, Sequel[:schedule], Sequel.function(:clock_timestamp)) - Sequel.cast("1 microsecond", :interval)

  TAKE_LEASE = Sequel::Postgres::AutoParameterize::PlaceholderLiteralizer.loader(DB.dataset) do |pl, ds|
    ds.with_sql("UPDATE strand
SET
  lease = (CURRENT_TIMESTAMP + CAST('120 seconds' AS interval)),
  try = (try + 1),
  schedule = (CURRENT_TIMESTAMP + ((least(power(2, least(try, 20)), 600) * random()) * CAST('1 second' AS interval)))
WHERE ((id IN (SELECT id FROM strand WHERE (id = ?) FOR NO KEY UPDATE SKIP LOCKED))
  AND (exitval IS NULL)
  AND (lease < CURRENT_TIMESTAMP))
RETURNING *",
      pl.arg)
  end

  RELEASE_LEASE = Sequel::Postgres::AutoParameterize::PlaceholderLiteralizer.loader(DB.dataset) do |pl, ds|
    ds.with_sql("UPDATE strand SET lease = now() - '1000 years'::interval WHERE id = ? AND lease = ? RETURNING id", pl.arg, pl.arg)
  end

  def take_lease_and_reload
    affected = TAKE_LEASE.first(id)
    lease_checked!(affected)
    return false unless affected

    @lease_time = lease_time = affected.fetch(:lease)

    # Also operate as reload query
    _refresh_set_values(affected)
    _clear_changed_columns(:refresh)
    @subject = :reload
    @lease_released = nil

    begin
      yield
    ensure
      @lease_time = nil

      if @deleted
        if exists?
          raise InternalError, "BUG: strand with @deleted set still exists in the database"
        end
      else
        begin
          @lease_released = RELEASE_LEASE.get(id, lease_time) == id if @lease_released.nil?

          unless @lease_released
            Clog.emit("lease violated data", {lease_clear_debug_snapshot: this.all})
            raise InternalError, "BUG: lease violated"
          end
        ensure
          if @exited
            # Siblings that have not finished yet. This child has already set its
            # own exitval above, so it doesn't count itself.
            unfinished_siblings_ds = Strand.from { strand.as(:siblings) }
              .where(parent_id: Sequel[:strand][:id])
              .where(exitval: nil)
              .select(1)

            # When this is the last child to finish, schedule the parent
            # immediately so it can reap right away instead of waiting out reap's
            # 120s fallback nap.
            #
            # We do this after the lease for the child has been released. It's
            # possible that multiple children could be calling this update
            # concurrently, but that is fine. We must avoid the case where this
            # is not called by the last exiting child, as that otherwise can
            # result in up to 120s delay in parent strand execution. Guarding on
            # unfinished (exitval IS NULL) siblings does that: the last child to
            # commit its exitval sees no remaining unfinished siblings and wakes
            # the parent.
            Strand
              .where(id: parent_id)
              .exclude(unfinished_siblings_ds.exists)
              .update(schedule: SCHEDULE_NO_LATER_THAN_NOW)
          end
        end
      end
    end
  end

  # Dispatch the strand as soon as possible, for use by a strand that
  # finished work another strand waits for. A strand that is already
  # overdue keeps its schedule, so waking it cannot demote it. If a
  # semaphore argument is given, incr the semaphore (which includes
  # the schedule change)
  def wakeup_waiting_strand(key = "waiting_strand_id", semaphore: nil)
    if (id = stack[0].delete(key))
      modified!(:stack)
      if semaphore
        Semaphore.incr(id, semaphore)
      else
        Strand.where(id:).update(schedule: SCHEDULE_NO_LATER_THAN_NOW)
      end
    end
  end

  def self.prog_verify(prog)
    case prog.name
    when /\AProg::(.*)\z/
      $1
    else
      raise InternalError, "BUG: prog must be in Prog module"
    end
  end

  def load(snap = nil)
    prog_class.new(self, snap)
  end

  def prog_class
    Object.const_get("::Prog::" + prog)
  end

  def prog_run(&)
    prog_class.new(self, false).run(&)
  end

  POSTGRES_SERVER_WITH_RESOURCE = ->(s) { s.is_a?(PostgresServer) && s.resource }

  def unsynchronized_run
    start_time = Time.now
    run_prog = prog
    run_label = label
    prog_label = "#{run_prog}.#{run_label}"
    outer_strand_run = Thread.current[:strand_run]
    Thread.current[:strand_run] = [run_prog, run_label]
    top_frame = stack.first

    if label == top_frame["deadline_target"]
      Page.from_tag_parts("Deadline", id, prog, top_frame["deadline_target"])&.incr_resolve

      top_frame.delete("deadline_target")
      top_frame.delete("deadline_at")
      top_frame.delete("deadline_start")
      top_frame.delete("deadline_page")
      top_frame.delete("deadline_notified")
      top_frame.delete("deadline_message")

      modified!(:stack)
    end

    effective_prog = prog
    stack.each do |frame|
      if (deadline_at = frame["deadline_at"]) && !frame["deadline_notified"] && start_time > Time.new(deadline_at)
        sbj = subject
        extra_data = case sbj
        when Vm
          {vm_host: sbj.vm_host&.ubid, data_center: sbj.vm_host&.data_center, boot_image: sbj.boot_image, location: sbj.location.display_name, arch: sbj.arch, vcpus: sbj.vcpus, ipv4: sbj.ip4_string,
           required_availability_zone: top_frame["required_availability_zone"]}
        when VmHost
          {data_center: sbj.data_center, location: sbj.location.display_name, arch: sbj.arch, ipv4: sbj.sshable.host, total_cores: sbj.total_cores, allocation_state: sbj.allocation_state, os_version: sbj.os_version, vm_count: sbj.vms_dataset.count}
        when VmHostSlice
          vm_host = sbj.vm_host
          {vm_host: vm_host.ubid, data_center: vm_host.data_center, location: vm_host.location.display_name, arch: vm_host.arch}
        when GithubRunner
          {label: sbj.label, installation: sbj.installation.ubid, vm: sbj.vm&.ubid, vm_host: sbj.vm&.vm_host&.ubid, data_center: sbj.vm&.vm_host&.data_center}
        when POSTGRES_SERVER_WITH_RESOURCE
          {resource_name: sbj.resource.name, role: sbj.primary? ? "primary" : "standby", location: sbj.resource.location.display_name, needs_recycling: sbj.needs_recycling?}
        else
          {}
        end
        extra_data.compact!
        deadline_message = frame["deadline_message"]
        summary = "#{ubid} #{deadline_message ? "did not #{deadline_message} within deadline" : "has an expired deadline"}! #{effective_prog}.#{label} did not reach #{frame["deadline_target"]} on time"
        if frame["deadline_page"] == false
          Clog.emit(summary, {expired_deadline: {strand: ubid, prog: effective_prog, label:, deadline_target: frame["deadline_target"]}.merge(extra_data)})
        else
          severity = (page = frame["deadline_page"]).is_a?(String) ? page : "error"
          Prog::PageNexus.assemble(summary, ["Deadline", id, effective_prog, frame["deadline_target"]], ubid, resource_id: id, severity:, extra_data:)
        end
        frame["deadline_notified"] = true
        modified!(:stack)
      end

      if (link = frame["link"])
        effective_prog = link[0]
      end
    end

    unless top_frame["last_label_changed_at"]
      top_frame["last_label_changed_at"] = time_string(start_time)
      modified!(:stack)
    end

    begin
      prog_run do |prog_action|
        case prog_action
        when Prog::Base::Nap
          raise validation_failed_error unless valid?

          seconds = prog_action.seconds
          unless seconds == 0
            closest_unnotified_deadline = stack.filter_map do |frame|
              if frame["deadline_at"] && !frame["deadline_notified"]
                Time.new(frame["deadline_at"])
              end
            end.min
            if closest_unnotified_deadline
              deadline_seconds = (closest_unnotified_deadline - Time.now).clamp(0, nil)
              seconds = seconds.clamp(0, deadline_seconds) + 0.001
            end
          end

          # Compare-and-set with schedule as the optimistic concurrency
          # control key: apply the nap only if schedule still holds the
          # lease-time value. A concurrent wake wrote through
          # SCHEDULE_NO_LATER_THAN_NOW, guaranteed to differ from it, so
          # the wake-up schedule survives the nap.
          values[:schedule] = Sequel.lit("CASE WHEN schedule = ? THEN clock_timestamp() + (? * '1 second'::interval) ELSE schedule END", schedule, seconds)
          modified!(:schedule)

          self.try = 0
          unsynchronized_run_release_lease(prog_action) do
            save_changes(validate: false, transaction: false)
          end
        when Prog::Base::Hop
          hp = prog_action
          label_duration = Time.now - Time.new(top_frame["last_label_changed_at"])
          Clog.emit("hopped", {strand_hopped: {strand: ubid, duration: label_duration, from: prog_label, to: "#{hp.new_prog}.#{hp.new_label}"}})
          to = (hp.new_prog == run_prog) ? hp.new_label.to_s : "#{hp.new_prog}.#{hp.new_label}"
          ControlPlaneMetrics.observe_strand_label(prog: run_prog, label: run_label, outcome: "hop", to:, duration: label_duration)
          top_frame["last_label_changed_at"] = time_string(Time.now)
          modified!(:stack)
          set(**hp.strand_update_args, try: 0)
          raise validation_failed_error unless valid?

          values[:schedule] = hp.schedule
          modified!(:schedule)
          unsynchronized_run_release_lease(prog_action) do
            save_changes(validate: false, transaction: false)
          end
        when Prog::Base::Exit
          ext = prog_action
          label_duration = Time.now - Time.new(top_frame["last_label_changed_at"])
          Clog.emit("exited", {strand_exited: {strand: ubid, duration: label_duration, from: prog_label}})
          ControlPlaneMetrics.observe_strand_label(prog: run_prog, label: run_label, outcome: "exit", to: "", duration: label_duration)

          self.exitval = ext.exitval
          self.retval = nil

          if parent_id
            raise validation_failed_error unless valid?
            values[:schedule] = Sequel::CURRENT_TIMESTAMP
            modified!(:schedule)
            unsynchronized_run_release_lease(prog_action) do
              save_changes(validate: false, transaction: false)
            end
            @exited = true
          else
            DB.transaction do
              save_changes
              # No parent Strand to reap here, so self-reap.
              semaphores_dataset.delete
              destroy
            end
            @deleted = true
          end
        else
          raise InternalError, "BUG: Prog #{prog}##{label} did not provide flow control"
        end

        prog_action
      end
    rescue RunError, InternalError, Sequel::DatabaseDisconnectError, Sequel::DatabaseConnectionError
      raise
    rescue => ex
      # Do not wrap errors in pry
      raise if Sshable.repl?

      # Wrap errors in non-pry, and emit for the strand actually causing the error.
      duration = Time.now - start_time
      Clog.emit("exception terminates strand run", Util.exception_to_hash(ex, into: {strand_error: {strand: ubid, try:, duration:, from: prog_label}}))
      raise RunError.new(self)
    end
  ensure
    Thread.current[:strand_run] = outer_strand_run
    duration = Time.now - start_time
    ControlPlaneMetrics.observe_strand_run(prog: run_prog, label: run_label, duration:)
    Clog.emit("finished strand", {strand_finished: {strand: ubid, try:, duration:, prog_label:}}) if duration > 1
  end

  LEASE_RELEASE_VALUE = Sequel.lit("now() - '1000 years'::interval").freeze

  def unsynchronized_run_release_lease(ret)
    return yield if ret.allow_another_run? || @lease_time.nil?

    begin
      values[:lease] = LEASE_RELEASE_VALUE
      modified!(:lease)
      yield
    rescue Sequel::NoExistingObject
      @lease_released = false
    ensure
      if values[:lease].equal?(LEASE_RELEASE_VALUE) && Thread.current.status != "aborting"
        values[:lease] = @lease_time
      else
        @lease_released = true
      end
    end
  end

  def _update_dataset
    if @lease_time
      super.where(lease: @lease_time)
    else
      super
    end
  end

  def run(seconds = 0)
    raise InternalError, "already deleted" if @deleted

    deadline = clock_time + seconds
    take_lease_and_reload do
      loop do
        ret = unsynchronized_run

        if clock_time > deadline || !ret.allow_another_run?
          return ret
        end
      end
    end
  end

  REAP_NAP = 157

  def run!
    res = run

    if res.is_a?(Prog::Base::Nap) && res.seconds == REAP_NAP
      child = child_res = nil
      children_dataset
        .by_schedule
        .where_all(Sequel.lit("lease < now() AND exitval IS NULL")) do
          if (it_res = it.run)
            child = it
            child_res = it_res
            break
          end
        end

      res = [res, child_res, child] if child_res
    end

    res
  end

  def time_string(time)
    time.strftime("%F %T.%6N %z")
  end

  def clock_time
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  PROGS_WITHOUT_DELETED_RECORD = [
    prog_verify(Prog::LearnHypervisor),
  ].freeze

  private

  def create_deleted_record
    super unless prog.end_with?("Nexus") || PROGS_WITHOUT_DELETED_RECORD.include?(prog)
  end
end

# Table: strand
# Columns:
#  id        | uuid                     | PRIMARY KEY
#  parent_id | uuid                     |
#  schedule  | timestamp with time zone | NOT NULL DEFAULT now()
#  lease     | timestamp with time zone | NOT NULL DEFAULT (now() - '1000 years'::interval)
#  prog      | text                     | NOT NULL
#  label     | text                     | NOT NULL
#  stack     | jsonb                    | NOT NULL DEFAULT '[{}]'::jsonb
#  exitval   | jsonb                    |
#  retval    | jsonb                    |
#  try       | integer                  | NOT NULL DEFAULT 0
# Indexes:
#  strand_pkey                  | PRIMARY KEY btree (id)
#  strand_parent_id_idx         | btree (parent_id) WHERE parent_id IS NOT NULL
#  strand_schedule_id_lease_idx | btree (schedule, id, lease) WHERE exitval IS NULL
# Foreign key constraints:
#  strand_parent_id_fkey | (parent_id) REFERENCES strand(id)
# Referenced By:
#  semaphore | semaphore_strand_id_fkey | (strand_id) REFERENCES strand(id)
#  strand    | strand_parent_id_fkey    | (parent_id) REFERENCES strand(id)
