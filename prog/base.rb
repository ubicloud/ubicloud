# frozen_string_literal: true

class Prog::Base
  attr_reader :strand, :subject_id

  # simplecov:disable
  if Config.override_dir
    Overrider.setup_overrides(self, Config.override_dir)
  elsif Config.unfrozen_test?
    Overrider.setup_overrides(self, "spec/overrider_test")
  end
  # simplecov:enable

  def initialize(strand, snap = nil)
    @snap = if snap == false
      nil
    else
      snap || SemSnap.new(strand)
    end
    @strand = strand
    @subject_id = frame.dig("subject_id") || @strand.id
  end

  def self.frame_reader(*attr)
    attr.each do |attr|
      attr = attr.to_s
      define_method(attr) { frame[attr] }
    end
  end

  def self.frame_accessor(*attr)
    frame_reader(*attr)

    attr.each do |attr|
      attr = attr.to_s
      define_method(:"#{attr}=") do |v|
        strand.modified!(:stack)
        @frame = nil
        strand.stack[0][attr] = v
      end
    end
  end

  frame_reader :link
  frame_accessor :deadline_at, :deadline_target, :deadline_start, :deadline_page, :deadline_message

  # Searches the stack for the Prog that caused execution of the code,
  # which can be useful in logging from nested method calls.
  def self.current_prog
    caller_locations.reverse_each { return it.label if it.label.start_with?("Prog::") && !it.label.start_with?("Prog::Base") }
    nil
  end

  def self.subject_is(*names)
    names.each do |name|
      class_eval %(
def #{name}
  @#{name} ||= #{camelize(name.to_s)}[@subject_id]
end
), __FILE__, __LINE__ - 4
      subject_class = Object.const_get(camelize(name.to_s))
      if subject_class.respond_to?(:semaphore_names)
        semaphore(*subject_class.semaphore_names)
      end
    end
  end

  def self.semaphore(*names)
    names.map!(&:intern)
    names << :destroying if names.include?(:destroy) && !names.include?(:destroying)
    names.each do |name|
      define_method :"incr_#{name}" do
        @snap.incr(name)
      end

      define_method :"decr_#{name}" do
        @snap.decr(name)
      end

      define_method :"#{name}_set?" do
        @snap.set?(name)
      end

      class_eval %{
def when_#{name}_set?
  if @snap.set?(#{name.inspect})
    yield
  end
end
}, __FILE__, __LINE__ - 6
    end
  end

  @labels = []
  singleton_class.attr_reader :labels

  def self.inherited(subclass)
    subclass.instance_variable_set(:@labels, @labels.dup)
    super
  end

  def self.label(label)
    @labels << label unless @labels.include?(label)

    if label == :destroy
      define_method :"hop_#{label}" do
        incr_destroying
        dynamic_hop label
      end
    else
      define_method :"hop_#{label}" do
        dynamic_hop label
      end
    end
  end

  private def run_before_run_and_label
    catch(:prog_return) do
      before_run
      public_send(strand.label)
      nil
    end
  end

  private def run_prog_return(prog_return)
    if prog_return.is_a?(Proc)
      catch(:prog_return) do
        prog_return.call
        nil
      end
    else
      prog_return
    end
  end

  def self.transaction(&)
    DB.transaction(&)
  end

  def run
    if transaction_around_run?
      self.class.transaction do
        yield SemSnap.use(strand) { |snap|
          @snap = snap
          run_prog_return(run_before_run_and_label)
        }
      end
    else
      @snap = SemSnap.new(strand, deferred: true)

      prog_return = run_before_run_and_label

      skip_transaction = case prog_return
      when Nap, Hop
        true
      when Exit
        strand.parent_id
      end

      if skip_transaction
        check_snap_empty!
        yield prog_return
      else
        self.class.transaction do
          prog_return = run_prog_return(prog_return)
          @snap.apply
          yield prog_return
        end
      end
    end
  end

  def transaction_around_run?
    true
  end

  if Config.unfrozen_test? && ENV["FORCE_AUTOLOAD"] == "1"
    class InvalidTransactionUse < StandardError
    end

    DB.instance_variable_set(:@disallow_transactions, false)
    DB.instance_variable_set(:@disallow_modifications, false)
    DB.extend(Module.new do
      def disallow_transactions?
        @disallow_transactions
      end

      def disallow_modifications?
        @disallow_modifications
      end

      def allow_modifications!
        @disallow_modifications = false
      end

      def allow_transactions!
        @disallow_transactions = @disallow_modifications = false
      end

      def disallow_transactions!(label)
        @disallow_transactions = @disallow_modifications = label
      end

      def transaction(opts = Sequel::OPTS)
        if (label = disallow_transactions?) && !opts[:skip_transaction]
          raise InvalidTransactionUse, "Transactions not allowed between label start and start_transaction call in this prog label (#{label})"
        end
        super
      end

      def execute(sql, ...)
        if (label = disallow_modifications?) && (md = /\b(INSERT|UPDATE|DELETE)\b/.match(sql))
          raise InvalidTransactionUse, "#{md[1]} is not allowed between label start and start_transaction call in this prog label (#{label})"
        end
        super
      end
    end)

    singleton_class.prepend(Module.new do
      def label(label)
        unless @label_override_methods
          @label_override_methods = Module.new
          prepend @label_override_methods
        end

        @label_override_methods.define_method label do
          @strand.set(label:)
          unless (tar = transaction_around_run?)
            if DB.disallow_transactions?
              raise InvalidTransactionUse, "transactions already disallowed (possible nested call to label #{label})"
            end

            DB.disallow_transactions!("#{self.class.name}##{label}")
          end
          super()
        ensure
          unless tar
            DB.allow_transactions!
          end
        end

        super
      end
    end)

    def allow_database_modifications!
      DB.allow_modifications!
    end

    def check_snap_empty!
      if @snap.changes_to_apply?
        raise InvalidTransactionUse, "sem_snap has semaphore decrements to apply, start a transaction before decrementing semaphores"
      end
    end

    def start_transaction(&block)
      DB.allow_transactions!
      throw :prog_return, block
    end
    # simplecov:disable
  else
    def check_snap_empty!
    end
    alias_method :allow_database_modifications!, :check_snap_empty!

    def start_transaction(&block)
      throw :prog_return, block
    end
    # simplecov:enable
  end

  def start_transaction_if_needed(&block)
    if transaction_around_run?
      yield
    else
      start_transaction(&block)
    end
  end

  def before_run
    if defined?(destroy_set?)
      if !destroying_set?
        raise Strand::InternalError, "BUG: destroying semaphore not set on destroy label" if @strand.label == "destroy"
        if destroy_set?
          # before_destroy can write to the database, for example to finalize
          # billing records. Those writes must commit together with the flow
          # control, also when the label runs outside a transaction.
          start_transaction_if_needed do
            send(:before_destroy) if respond_to?(:before_destroy)
            if defined?(hop_destroy)
              hop_destroy
            else
              pop "exiting early due to destroy semaphore"
            end
          end
        end
      elsif destroy_set? && @strand.stack.count > 1
        # When a strand has multiple frames in its stack, and it is destroyed, the top
        # frame destroys the associated entities and pops. Then next frame continues to
        # work, but fails because the entities are already destroyed. This is fixed by
        # first popping all frames but the last one, and then switching to the destroy
        # label to handle cleanup.
        pop "operation is cancelled due to explicitly requested destruction"
      end
    end
  end

  def prog_return(flow_control)
    throw(:prog_return, flow_control)
  end

  def hibernate
    nap(60 * 60 * 24 * 365 * 1000)
  end

  def nap(seconds = 30)
    prog_return Nap.new(seconds)
  end

  def pop(arg)
    outval = Sequel.pg_jsonb_wrap(
      case arg
      when String
        {"msg" => arg}
      when Hash
        arg
      else
        raise Strand::InternalError, "BUG: must pop with string or hash"
      end,
    )

    if strand.stack.length > 0 && link
      # This is a multi-level stack with a back-link, i.e. one prog
      # calling another in the same Strand of execution.  The thing to
      # do here is pop the stack entry.
      pg = Page.from_tag_parts("Deadline", strand.id, strand.prog, deadline_target)
      pg&.incr_resolve

      old_prog = strand.prog
      old_label = strand.label
      prog, label = link

      prog_return Hop.new(old_prog, old_label, nil,
        {retval: outval,
         stack: Sequel.pg_jsonb_wrap(@strand.stack[1..]),
         prog:, label:})
    else
      raise Strand::InternalError, "BUG: expect no stacks exceeding depth 1 with no back-link" if strand.stack.length > 1

      pg = Page.from_tag_parts("Deadline", strand.id, strand.prog, deadline_target)
      pg&.incr_resolve

      # Child strand with zero or one stack frames, set exitval. Clear
      # retval to avoid confusion, as it would have been set in a
      # previous intra-strand stack pop.
      prog_return Exit.new(strand, outval)
    end
  end

  Exit = Data.define(:strand, :exitval) do
    def to_s
      "Strand exits from #{strand.prog}##{strand.label} with #{exitval}"
    end

    def allow_another_run?
      false
    end
  end

  Hop = Data.define(:old_prog, :old_label, :nap, :strand_update_args) do
    def new_label
      strand_update_args[:label] || old_label
    end

    def new_prog
      strand_update_args[:prog] || old_prog
    end

    def schedule
      now = Sequel.function(:clock_timestamp)
      nap ? (now + Sequel.cast("1 seconds", :interval) * nap) : now
    end

    def allow_another_run?
      nap.nil?
    end

    def to_s
      "hop #{old_prog}##{old_label} -> #{new_prog}##{new_label}#{" (nap #{nap})" if nap}"
    end
  end

  class Nap
    attr_reader :seconds

    def initialize(seconds)
      @seconds = seconds
      freeze
    end

    def allow_another_run?
      seconds == 0
    end

    def to_s
      "nap for #{seconds} seconds"
    end
  end

  def frame
    @frame ||= strand.stack.first.dup.freeze
  end

  def seconds_in_label
    (changed_at = frame["last_label_changed_at"]) ? Time.now - Time.new(changed_at) : 0
  end

  def retval
    strand.retval
  end

  def hop_push(next_label, prog, **)
    next_label = next_label.to_s if Symbol === next_label
    _push(prog, **, old_label: next_label)
  end

  def push(prog, new_frame = {}, label = "start")
    _push(prog, new_frame:, label:)
  end

  private def _push(prog, new_frame: {}, label: "start", old_label: strand.label)
    old_prog = strand.prog
    new_frame = {"subject_id" => @subject_id, "link" => [old_prog, old_label]}.merge(new_frame)

    prog_return Hop.new(old_prog, old_label, nil,
      {prog: Strand.prog_verify(prog), label:,
       stack: [new_frame] + strand.stack, retval: nil})
  end

  def bud(prog, new_frame = {}, label = "start")
    new_frame = {"subject_id" => @subject_id}.merge(new_frame)
    strand.add_child(
      id: Strand.generate_uuid,
      prog: Strand.prog_verify(prog),
      label:,
      stack: Sequel.pg_jsonb_wrap([new_frame]),
    )
  end

  # Process child strands
  #
  # Reapable children (child strands that have exited) are destroyed.
  # If a reaper argument is given, it is called with each child after
  # the child is destroyed.
  #
  # If there are no reapable children:
  #
  # * If hop is given: hops to the target
  # * If block is given: yields to block
  #
  # If there are still active children:
  #
  # * If fallthrough is true: returns nil
  # * Otherwise, naps for given or default amount of time
  #
  # fallthrough: :when_idle naps while children are active,
  # then returns nil once none remain, so a caller can wait for children
  # and continue in place.
  def reap(hop = nil, reaper: nil, nap: nil, fallthrough: false, strand: self.strand, prog: nil)
    dataset = strand.children_dataset
    dataset = dataset.where(prog:) if prog
    children = dataset
      .by_schedule
      .select_append(Sequel.lit("lease < now() AND exitval IS NOT NULL").as(:reapable))
      .all

    reapable_children, active_children = children.partition { it.values.delete(:reapable) }

    reapable_children.each do |child|
      # In case the child strand has its own child strand that needs to be
      # reaped, it should be reaped here, otherwise the child.destroy
      # later results in a foreign key violation.
      reap(fallthrough: true, strand: child)

      # Clear any semaphores that get added to a exited Strand prog,
      # since incr is entitled to be run at *any time* (including
      # after exitval is set, though it doesn't do anything) and any
      # such incements will prevent deletion of a Strand via
      # foreign_key
      child.semaphores_dataset.delete
      child.destroy
      reaper&.call(child)
    end

    # Parent is now a leaf, hop to given label, or yield if no label
    if active_children.empty?
      if hop
        dynamic_hop(hop)
      elsif block_given?
        yield
      end
    end

    fallthrough = false if fallthrough == :when_idle && !active_children.empty?
    unless fallthrough
      # Parent is not a leaf, nap for given time.
      nap(nap || Strand::REAP_NAP)
    end
  end

  def delete_from_stack(*keys)
    frame = strand.stack.first
    keys.flatten!
    keys.each { frame.delete(it) }
    strand.modified!(:stack)
    @frame = nil
  end

  def hop_wait_and_wakeup_waiting_strand(semaphore: nil)
    strand.wakeup_waiting_strand(semaphore:)
    hop_wait
  end

  # A non-terminal wake for a waiter that overlaps work with this strand
  # rather than waiting for it to reach wait. It takes the frame key so its
  # signal does not consume the waiting_strand_id that the wait wake uses.
  def wakeup_waiting_strand(key)
    strand.wakeup_waiting_strand(key)
  end

  # A hop is a kind of jump, as in, like a jump instruction.
  private def dynamic_hop(label, nap: nil)
    raise Strand::InternalError, "BUG: #hop only accepts a symbol" unless label.is_a? Symbol
    raise Strand::InternalError, "BUG: not valid hop target" unless self.class.labels.include? label

    label = label.to_s
    prog_return Hop.new(@strand.prog, @strand.label, nap, {label:, retval: nil})
  end

  def nap_hop(nap, label)
    dynamic_hop(label, nap:)
  end

  private def time_string(time)
    strand.time_string(time)
  end

  def register_deadline(new_deadline_target, deadline_in, message:, allow_extension: false, page: true)
    if page.is_a?(String) && !Page::SEVERITY_ORDER.key?(page)
      raise Strand::InternalError, "BUG: invalid deadline page severity: #{page.inspect}"
    end

    time = Time.now
    new_deadline = time + deadline_in

    if deadline_at.nil? ||
        deadline_target != new_deadline_target ||
        allow_extension ||
        Time.new(deadline_at) > new_deadline

      resolve_deadline_target(deadline_target) if deadline_target != new_deadline_target

      self.deadline_target = new_deadline_target
      self.deadline_page = page
      self.deadline_message = message

      if allow_extension.is_a?(Integer)
        self.deadline_start ||= time_string(time)
        cap = Time.new(deadline_start) + allow_extension
        new_deadline = [new_deadline, cap].min
      end

      self.deadline_at = time_string(new_deadline)
    end
  end

  def unregister_deadline(deadline_target)
    resolve_deadline_target(deadline_target)
    delete_from_stack("deadline_at", "deadline_target", "deadline_start", "deadline_page", "deadline_message")
  end

  def resolve_deadline_target(deadline_target)
    Page.from_tag_parts("Deadline", strand.id, strand.prog, deadline_target)&.incr_resolve
  end

  # Copied from sequel/model/inflections.rb's camelize, to convert
  # table names into idiomatic model class names.
  private_class_method def self.camelize(s)
    s.gsub(/\/(.?)/) { |x| "::#{x[-1..].upcase}" }.gsub(/(^|_)(.)/) { |x| x[-1..].upcase }
  end
end
