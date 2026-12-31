# frozen_string_literal: true

require_relative "../../../model/spec_helper"
require "aws-sdk-ec2"

RSpec.describe Prog::Vm::Aws::TerminateInstances do
  subject(:nx) { described_class.new(st) }

  let(:project) { Project.create(name: "terminate-instances-project") }

  let(:location) {
    Location.create(
      name: "us-west-2",
      display_name: "aws-us-west-2",
      ui_name: "AWS US West 2",
      visible: true,
      provider: "aws",
      project_id: project.id,
    )
  }

  let(:other_location) {
    Location.create(
      name: "eu-west-1",
      display_name: "aws-eu-west-1",
      ui_name: "AWS EU West 1",
      visible: true,
      provider: "aws",
      project_id: project.id,
    )
  }

  let(:client) { Aws::EC2::Client.new(stub_responses: true) }

  let(:other_client) { Aws::EC2::Client.new(stub_responses: true) }

  let(:st) { Strand.create(prog: "Vm::Aws::TerminateInstances", label: "wait") }

  def waiting_vm(instance_id, location:, schedule:)
    vm = create_vm(project_id: project.id, location_id: location.id, name: "vm-#{instance_id}", unix_user: "runneradmin")
    AwsInstance.create_with_id(vm, instance_id:)
    Strand.create_with_id(vm, prog: "Vm::Aws::Nexus", label: "wait_instance_terminated", schedule:)
    vm
  end

  def waiting_vms(count, location:)
    now = Time.now
    Array.new(count) do |i|
      waiting_vm(format("i-%017x", i + 1), location:, schedule: now + i)
    end
  end

  before do
    shared_client = client
    other_shared_client = other_client
    LocationCredentialAws.create_with_id(location, access_key: "test-access-key", secret_key: "test-secret-key")
    allow(Aws::EC2::Client).to receive(:new).with(credentials: anything, region: "us-west-2", retry_limit: 0, http_open_timeout: 5, http_read_timeout: 30).and_return(shared_client)
    allow(Aws::EC2::Client).to receive(:new).with(credentials: anything, region: "eu-west-1", retry_limit: 0, http_open_timeout: 5, http_read_timeout: 30).and_return(other_shared_client)
  end

  describe "#wait" do
    it "naps the configured interval when nothing is waiting" do
      expect { nx.wait }.to nap(10)
      expect(st.stack.first["deadline_target"]).to be_nil
      expect(st.stack.first["deadline_at"]).to be_nil
    end

    it "uses the configured interval" do
      expect(Config).to receive(:aws_terminate_instances_interval_seconds).and_return(30)
      expect { nx.wait }.to nap(30)
    end

    it "registers a deadline and hops to terminate when an instance is waiting" do
      waiting_vm("i-0123456789abcdef1", location:, schedule: Time.now)
      expect { nx.wait }.to hop("terminate")
      expect(nx.deadline_target).to eq("wait")
      expect(Time.new(nx.deadline_at)).to be_within(5).of(Time.now + 10 * 60)
    end

    it "ignores an instance whose strand already has the instance_terminated semaphore" do
      vm = waiting_vm("i-0123456789abcdef1", location:, schedule: Time.now)
      Semaphore.incr(vm.strand.id, :instance_terminated)
      expect { nx.wait }.to nap(10)
    end

    it "ignores an AWS vm whose strand is not waiting for termination" do
      vm = waiting_vm("i-0123456789abcdef1", location:, schedule: Time.now)
      vm.strand.update(label: "wait")
      expect { nx.wait }.to nap(10)
    end
  end

  describe "#terminate" do
    it "terminates waiting instances in one batch and signals their strands" do
      now = Time.now
      vm2 = waiting_vm("i-0123456789abcdef2", location:, schedule: now + 301)
      vm1 = waiting_vm("i-0123456789abcdef1", location:, schedule: now + 300)
      expect(Clog).to receive(:emit).with("AWS instances terminated", {aws_instances_terminated: {count: 2}}).once.and_call_original

      expect { nx.terminate }.to hop("wait", nap: 10)

      expect(client.api_requests.size).to eq(1)
      expect(client.api_requests.first[:params][:instance_ids]).to eq(["i-0123456789abcdef1", "i-0123456789abcdef2"])
      expect(Semaphore.where(name: "instance_terminated").count).to eq(2)
      expect(Semaphore.where(name: "instance_terminated").select_map(:strand_id)).to contain_exactly(vm1.strand.id, vm2.strand.id)
      expect(vm1.strand.reload.schedule).to be <= Time.now
      expect(vm2.strand.reload.schedule).to be <= Time.now
    end

    it "terminates waiting instances in batches of the configured size" do
      expect(Config).to receive(:aws_terminate_instances_batch_size).and_return(2)
      vms = waiting_vms(3, location:)
      instance_ids = vms.map { it.aws_instance.instance_id }

      expect { nx.terminate }.to hop("wait", nap: 10)

      expect(client.api_requests.map { it[:params][:instance_ids].size }).to eq([2, 1])
      expect(client.api_requests.flat_map { it[:params][:instance_ids] }).to match_array(instance_ids)
      expect(Semaphore.where(name: "instance_terminated").count).to eq(3)
    end

    it "clamps the configured batch size to at least one" do
      expect(Config).to receive(:aws_terminate_instances_batch_size).and_return(0)
      waiting_vms(2, location:)

      expect { nx.terminate }.to hop("wait", nap: 10)

      expect(client.api_requests.map { it[:params][:instance_ids].size }).to eq([1, 1])
      expect(Semaphore.where(name: "instance_terminated").count).to eq(2)
    end

    it "stays in terminate while instances are left after a throttle" do
      expect(Config).to receive(:aws_terminate_instances_batch_size).and_return(2)
      vms = waiting_vms(3, location:)
      client.stub_responses(:terminate_instances, [{}, "RequestLimitExceeded"])
      expect(Clog).to receive(:emit)
        .with("AWS instance termination failed", hash_including(aws_instance_termination_failed: hash_including(location: "us-west-2", waiting: 3)))
        .and_call_original
      expect(Clog).to receive(:emit)
        .with("AWS instances terminated", {aws_instances_terminated: {count: 2}})
        .and_call_original

      expect { nx.terminate }.to hop("terminate", nap: 10)

      expect(client.api_requests.map { it[:params][:instance_ids].size }).to eq([2, 1])
      expect(Semaphore.where(name: "instance_terminated").count).to eq(2)
      expect(vms.last.strand.semaphores_dataset.where(name: "instance_terminated").count).to eq(0)
    end

    it "hops to terminate when the only batch is throttled" do
      vm = waiting_vm(format("i-%017x", 1), location:, schedule: Time.now)
      client.stub_responses(:terminate_instances, "RequestLimitExceeded")
      expect(Clog).not_to receive(:emit).with("AWS instances terminated", anything)

      expect { nx.terminate }.to hop("terminate", nap: 10)

      expect(vm.strand.semaphores_dataset.where(name: "instance_terminated").count).to eq(0)
    end

    it "signals the ids AWS reports as unknown and retries the rest" do
      ids = Array.new(3) { |i| format("i-%017x", i + 1) }
      ids.each_with_index { |id, i| waiting_vm(id, location:, schedule: Time.now + i) }
      client.stub_responses(:terminate_instances, [
        Aws::EC2::Errors::InvalidInstanceIDNotFound.new(nil, "The instance IDs '#{ids[0]}, #{ids[1]}' do not exist"),
        {},
      ])

      expect { nx.terminate }.to hop("wait", nap: 10)

      expect(client.api_requests.map { it[:params][:instance_ids] }).to eq([[ids[0], ids[1], ids[2]], [ids[2]]])
      expect(Semaphore.where(name: "instance_terminated").count).to eq(3)
    end

    it "signals a vm when the unknown-id error names it" do
      id = format("i-%017x", 1)
      vm = waiting_vm(id, location:, schedule: Time.now)
      client.stub_responses(:terminate_instances, Aws::EC2::Errors::InvalidInstanceIDNotFound.new(nil, "The instance IDs '#{id}' do not exist"))

      expect { nx.terminate }.to hop("wait", nap: 10)

      expect(client.api_requests.map { it[:params][:instance_ids] }).to eq([[id]])
      expect(vm.strand.semaphores_dataset.where(name: "instance_terminated").count).to eq(1)
    end

    it "hops to terminate when the unknown-id error names no instance in the batch" do
      vm = waiting_vm(format("i-%017x", 1), location:, schedule: Time.now)
      other_id = format("i-%017x", 2)
      client.stub_responses(:terminate_instances, Aws::EC2::Errors::InvalidInstanceIDNotFound.new(nil, "The instance IDs '#{other_id}' do not exist"))

      expect { nx.terminate }.to hop("terminate", nap: 10)

      expect(vm.strand.semaphores_dataset.where(name: "instance_terminated").count).to eq(0)
    end

    it "signals the unknown id and hops to terminate when the retry is throttled" do
      ids = Array.new(2) { |i| format("i-%017x", i + 1) }
      vms = ids.each_with_index.map { |id, i| waiting_vm(id, location:, schedule: Time.now + i) }
      client.stub_responses(:terminate_instances, [
        Aws::EC2::Errors::InvalidInstanceIDNotFound.new(nil, "The instance IDs '#{ids[0]}' do not exist"),
        "RequestLimitExceeded",
      ])

      expect { nx.terminate }.to hop("terminate", nap: 10)

      expect(Semaphore.where(name: "instance_terminated").select_map(:strand_id)).to contain_exactly(vms[0].strand.id)
    end

    it "hops to terminate when assuming the role fails" do
      LocationCredentialAws.create_with_id(other_location, assume_role: "arn:aws:iam::123456789012:role/test")
      waiting_vm(format("i-%017x", 1), location: other_location, schedule: Time.now)
      expect(Aws::AssumeRoleCredentials).to receive(:new).and_raise(Aws::STS::Errors::AccessDenied.new(nil, "denied"))

      expect { nx.terminate }.to hop("terminate", nap: 10)

      expect(Semaphore.where(name: "instance_terminated").count).to eq(0)
    end

    it "stops starting new batches once the pass budget is spent" do
      expect(Config).to receive(:aws_terminate_instances_batch_size).and_return(2)
      vms = waiting_vms(3, location:)
      now = Time.now
      expect(Time).to receive(:now).at_least(:once) { now }
      advance_clock = ->(_) do
        now += 21
        {}
      end
      client.stub_responses(:terminate_instances, advance_clock)

      expect { nx.terminate }.to hop("terminate", nap: 10)

      expect(client.api_requests.map { it[:params][:instance_ids].size }).to eq([2])
      expect(Semaphore.where(name: "instance_terminated").count).to eq(2)
      expect(vms.last.strand.semaphores_dataset.where(name: "instance_terminated").count).to eq(0)
    end

    context "with a second location" do
      before do
        LocationCredentialAws.create_with_id(other_location, access_key: "test-access-key", secret_key: "test-secret-key")
      end

      it "continues with the other location when one raises a networking error" do
        waiting_vm(format("i-%017x", 1), location:, schedule: Time.now)
        vm2 = waiting_vm(format("i-%017x", 2), location: other_location, schedule: Time.now + 1)
        client.stub_responses(:terminate_instances, Seahorse::Client::NetworkingError.new(Net::ReadTimeout.new))

        expect { nx.terminate }.to hop("terminate", nap: 10)

        expect(Semaphore.where(name: "instance_terminated").select_map(:strand_id)).to contain_exactly(vm2.strand.id)
      end

      it "hops to terminate when a location throttles with nothing terminated" do
        vm1 = waiting_vm(format("i-%017x", 1), location:, schedule: Time.now)
        waiting_vm(format("i-%017x", 2), location: other_location, schedule: Time.now + 1)
        other_client.stub_responses(:terminate_instances, "RequestLimitExceeded")

        expect { nx.terminate }.to hop("terminate", nap: 10)

        expect(Semaphore.where(name: "instance_terminated").select_map(:strand_id)).to contain_exactly(vm1.strand.id)
      end
    end
  end

  describe "run-through" do
    it "calls AWS before opening the transaction and writes inside it" do
      waiting_vm(format("i-%017x", 1), location:, schedule: Time.now)
      st.update(label: "terminate")
      transaction_started = false
      allow(Prog::Base).to receive(:transaction).and_wrap_original do |m, **kwargs, &block|
        transaction_started = true
        m.call(**kwargs, &block)
      end
      transaction_flags = []
      record_transaction = ->(_) do
        transaction_flags << transaction_started
        {}
      end
      client.stub_responses(:terminate_instances, record_transaction)

      expect(st.unsynchronized_run).to be_a(Prog::Base::Hop)
      expect(transaction_flags).to eq([false])
      expect(transaction_started).to be true
      expect(Semaphore.where(name: "instance_terminated").count).to eq(1)
    end

    it "naps without opening a transaction when nothing is waiting" do
      expect(Prog::Base).not_to receive(:transaction)
      expect(st.unsynchronized_run).to be_a(Prog::Base::Nap)
    end

    it "pages once while passes keep throttling and resolves the page on recovery" do
      waiting_vm(format("i-%017x", 1), location:, schedule: Time.now)
      waiting_vm(format("i-%017x", 2), location:, schedule: Time.now + 1)
      now = Time.now.floor
      expect(Time).to receive(:now).at_least(:once) { now }
      client.stub_responses(:terminate_instances, "RequestLimitExceeded")
      tag = Page.generate_tag("Deadline", st.id, "Vm::Aws::TerminateInstances", "wait")

      expect(st.unsynchronized_run).to be_a(Prog::Base::Hop)
      expect(st.unsynchronized_run).to be_a(Prog::Base::Hop)
      expect(st.reload.label).to eq("terminate")
      expect(Page.active.where(tag:).count).to eq(0)

      now += 601
      st.unsynchronized_run
      st.unsynchronized_run
      expect(Page.active.where(tag:).count).to eq(1)

      page = Page.active.first(tag:)
      client.stub_responses(:terminate_instances, {})
      expect(st.unsynchronized_run).to be_a(Prog::Base::Hop)
      expect(st.unsynchronized_run).to be_a(Prog::Base::Nap)
      expect(page.resolve_set?(cached: false)).to be true
    end

    it "pages when the backlog does not clear even though every pass terminates instances" do
      waiting_vm(format("i-%017x", 1), location:, schedule: Time.now)
      waiting_vm(format("i-%017x", 2), location: other_location, schedule: Time.now + 1)
      LocationCredentialAws.create_with_id(other_location, access_key: "test-access-key", secret_key: "test-secret-key")
      other_client.stub_responses(:terminate_instances, "RequestLimitExceeded")
      now = Time.now.floor
      expect(Time).to receive(:now).at_least(:once) { now }
      tag = Page.generate_tag("Deadline", st.id, "Vm::Aws::TerminateInstances", "wait")

      expect(st.unsynchronized_run).to be_a(Prog::Base::Hop)
      expect(st.unsynchronized_run).to be_a(Prog::Base::Hop)
      expect(st.reload.label).to eq("terminate")
      expect(Page.active.where(tag:).count).to eq(0)

      waiting_vm(format("i-%017x", 3), location:, schedule: Time.now)
      now += 601
      expect(st.unsynchronized_run).to be_a(Prog::Base::Hop)
      expect(st.reload.label).to eq("terminate")
      expect(Page.active.where(tag:).count).to eq(1)
      expect(Semaphore.where(name: "instance_terminated").count).to eq(2)
    end
  end
end
