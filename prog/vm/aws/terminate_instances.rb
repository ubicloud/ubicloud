# frozen_string_literal: true

class Prog::Vm::Aws::TerminateInstances < Prog::Base
  STRAND_ID = UBID.parse("staws1nstanceterm1natezzzz").to_uuid.freeze
  PASS_BUDGET = 20

  def transaction_around_run?
    false
  end

  label def wait
    nap Config.aws_terminate_instances_interval_seconds if waiting_ds.empty?

    register_deadline("wait", 10 * 60, message: "terminate AWS instances")
    hop_terminate
  end

  label def terminate
    started_at = Time.now
    terminated = []

    waiting = waiting_ds
      .join(:vm, id: Sequel[:aws_instance][:id])
      .order(Sequel[:strand][:schedule])
      .select_hash_groups(:location_id, [Sequel[:aws_instance][:id], :instance_id])
    waiting.each do |location_id, instances|
      location = Location[location_id]
      client = location.location_credential_aws.client(retry_limit: 0, http_open_timeout: 5, http_read_timeout: 30)
      instances.each_slice(Config.aws_terminate_instances_batch_size.clamp(1, 1000)) do |batch|
        break if Time.now - started_at > PASS_BUDGET

        begin
          client.terminate_instances(instance_ids: batch.map(&:last))
        rescue Aws::EC2::Errors::InvalidInstanceIDNotFound => e
          missing, batch = batch.partition { e.message.include?(it.last) }
          raise if missing.empty?

          terminated.concat(missing.map(&:first))
          retry unless batch.empty?
        end
        terminated.concat(batch.map(&:first))
      end
    rescue Aws::Errors::ServiceError, Seahorse::Client::NetworkingError => e
      Clog.emit("AWS instance termination failed", {aws_instance_termination_failed: Util.exception_to_hash(e, backtrace: nil, into: {location: location.name, waiting: instances.size})})
    end

    Clog.emit("AWS instances terminated", {aws_instances_terminated: {count: terminated.size}}) unless terminated.empty?

    waiting_count = waiting.sum { |_, instances| instances.size }
    start_transaction do
      Semaphore.incr(terminated, :instance_terminated)
      nap_hop(Config.aws_terminate_instances_interval_seconds, (terminated.size < waiting_count) ? :terminate : :wait)
    end
  end

  def waiting_ds
    AwsInstance
      .join(:strand, id: :id)
      .where(Sequel[:strand][:prog] => "Vm::Aws::Nexus", Sequel[:strand][:label] => "wait_instance_terminated")
      .exclude(Sequel[:aws_instance][:id] => Semaphore.where(name: "instance_terminated").select(:strand_id))
  end
end
