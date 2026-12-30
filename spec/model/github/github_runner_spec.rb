# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe GithubRunner do
  subject(:github_runner) {
    ins = GithubInstallation.create(installation_id: 123, name: "test-installation", type: "User", project_id: Project.create(name: "test").id)
    vm = create_vm(vm_host: create_vm_host, boot_image: "github-ubuntu-2204")
    Sshable.create_with_id(vm)
    described_class.create(repository_name: "test-repo", label: "ubicloud", vm_id: vm.id, location_id: vm.location_id, installation_id: ins.id)
  }

  def clog_emit_hash
    hash = nil
    message = "runner_tested"
    expect(Clog).to(receive(:emit).with(message, instance_of(Hash)).and_wrap_original do |original_method, *args, b|
      hash = b
      original_method.call(*args, hash)
    end)
    github_runner.log_duration(message, 10)
    hash[message]
  end

  it "observes durations by the requested vm size and architecture and whether it was concurrency limited" do
    github_runner.update(label: "ubicloud-standard-4-arm")
    expect { github_runner.observe_duration("allocation", 3, concurrency_limited: true) }
      .to change { control_plane_metric(:github_runner_duration_seconds, stage: "allocation", vm_size: "standard-4", arch: "arm64", concurrency_limited: "true").fetch("sum") }.by(a_value_within(0.001).of(3))
  end

  it "can log duration with a vm" do
    vm = github_runner.vm
    boot_image = BootImage.create(vm_host_id: vm.vm_host_id, name: "github-ubuntu-2204", version: "20251211", size_gib: 75)
    VmStorageVolume.create(vm_id: vm.id, boot: true, size_gib: 75, disk_index: 0, boot_image_id: boot_image.id)
    expect(clog_emit_hash).to eq({
      repository_name: "test-repo",
      ubid: github_runner.ubid,
      label: github_runner.label,
      duration: 10,
      conclusion: nil,
      vm_ubid: vm.ubid,
      arch: vm.arch,
      boot_image: boot_image.version,
      cores: vm.cores,
      vcpus: vm.vcpus,
      vm_host_ubid: vm.vm_host.ubid,
      data_center: vm.vm_host.data_center,
    })
  end

  it "can log duration with ch_version if the vm's strand has one" do
    vm = github_runner.vm
    Strand.create(prog: "Vm::Metal::Nexus", label: "start", stack: [{"ch_version" => "53.0"}]) { it.id = vm.id }
    expect(clog_emit_hash).to eq({
      repository_name: "test-repo",
      ubid: github_runner.ubid,
      label: github_runner.label,
      duration: 10,
      conclusion: nil,
      vm_ubid: vm.ubid,
      arch: vm.arch,
      boot_image: vm.boot_image,
      cores: vm.cores,
      vcpus: vm.vcpus,
      vm_host_ubid: vm.vm_host.ubid,
      data_center: vm.vm_host.data_center,
      ch_version: "53.0",
    })
  end

  it "can log duration when it's from a vm pool" do
    pool = VmPool.create(size: 1, vm_size: "standard-2", location_id: Location::HETZNER_FSN1_ID, boot_image: "github-ubuntu-2204", storage_size_gib: 86)
    vm = github_runner.vm
    vm.update(pool_id: pool.id)
    expect(clog_emit_hash).to eq({
      repository_name: "test-repo",
      ubid: github_runner.ubid,
      label: github_runner.label,
      duration: 10,
      conclusion: nil,
      vm_ubid: vm.ubid,
      arch: vm.arch,
      boot_image: vm.boot_image,
      cores: vm.cores,
      vcpus: vm.vcpus,
      vm_host_ubid: vm.vm_host.ubid,
      data_center: vm.vm_host.data_center,
      vm_pool_ubid: pool.ubid,
    })
  end

  it "can log duration with vhost block backend version" do
    vm = github_runner.vm
    vhost_block_backend = create_vhost_block_backend(vm_host_id: vm.vm_host_id)
    boot_image = BootImage.create(vm_host_id: vm.vm_host_id, name: "github-ubuntu-2204", version: "20251211", size_gib: 75)
    VmStorageVolume.create(
      vm_id: vm.id,
      boot: true,
      size_gib: 75,
      disk_index: 0,
      boot_image_id: boot_image.id,
      vhost_block_backend_id: vhost_block_backend.id,
      vring_workers: 4,
    )

    expect(clog_emit_hash).to eq({
      repository_name: "test-repo",
      ubid: github_runner.ubid,
      label: github_runner.label,
      duration: 10,
      conclusion: nil,
      vm_ubid: vm.ubid,
      arch: vm.arch,
      boot_image: boot_image.version,
      vhost_block_backend_version: vhost_block_backend.version,
      cores: vm.cores,
      vcpus: vm.vcpus,
      vm_host_ubid: vm.vm_host.ubid,
      data_center: vm.vm_host.data_center,
    })
  end

  it "can log duration when vm does not have vm_host" do
    github_runner.vm.update(vm_host_id: nil)
    vm = github_runner.vm
    AwsInstance.create_with_id(vm.id, instance_id: "i-0123456789abcdefg")
    expect(clog_emit_hash).to eq({
      repository_name: "test-repo",
      ubid: github_runner.ubid,
      label: github_runner.label,
      duration: 10,
      instance_id: "i-0123456789abcdefg",
      conclusion: nil,
      vm_ubid: vm.ubid,
      arch: vm.arch,
      boot_image: vm.boot_image,
      cores: vm.cores,
      vcpus: vm.vcpus,
    })
  end

  it "can log duration without a vm" do
    github_runner.update(vm_id: nil, location_id: nil)
    expect(clog_emit_hash).to eq({
      repository_name: "test-repo",
      ubid: github_runner.ubid,
      label: github_runner.label,
      duration: 10,
      conclusion: nil,
    })
  end

  it "provisions a spare runner and increments the spare_runner_provisioned semaphore" do
    Strand.create_with_id(github_runner, prog: "Github::GithubRunnerNexus", label: "start")

    spare_runner = github_runner.provision_spare_runner

    expect(spare_runner).to be_a(described_class)
    expect(spare_runner.installation_id).to eq(github_runner.installation_id)
    expect(spare_runner.repository_name).to eq(github_runner.repository_name)
    expect(spare_runner.label).to eq(github_runner.label)
    expect(spare_runner.spare_runner_set?(cached: false)).to be(true)
    expect(github_runner.spare_runner_provisioned_set?(cached: false)).to be(true)
  end

  it "provisions a spare runner using the runner's repository_id without looking up the repository" do
    repository = GithubRepository.create(name: "test-repo", installation_id: github_runner.installation_id)
    github_runner.update(repository_id: repository.id)
    expect(Prog::Github::GithubRepositoryNexus).not_to receive(:repository_id)

    spare_runner = github_runner.provision_spare_runner

    expect(spare_runner.repository_id).to eq(repository.id)
  end

  it "preserves the actual label when provisioning a spare runner" do
    github_runner.update(label: "ubicloud-standard-4", actual_label: "custom-label")
    Strand.create_with_id(github_runner, prog: "Github::GithubRunnerNexus", label: "start")

    spare_runner = github_runner.provision_spare_runner

    expect(spare_runner.label).to eq("ubicloud-standard-4")
    expect(spare_runner.actual_label).to eq("custom-label")
  end

  it "does not provision another spare runner once one has been provisioned" do
    Strand.create_with_id(github_runner, prog: "Github::GithubRunnerNexus", label: "start")
    github_runner.incr_spare_runner_provisioned

    expect {
      expect(github_runner.provision_spare_runner).to be_nil
    }.not_to change(described_class, :count)
  end

  it "does not provision a spare runner if the project has hit spending cutoff" do
    Strand.create_with_id(github_runner, prog: "Github::GithubRunnerNexus", label: "start")
    github_runner.project.update(cutoff_at: Time.now)

    expect {
      expect(github_runner.provision_spare_runner).to be_nil
    }.not_to change(described_class, :count)
    expect(github_runner.spare_runner_provisioned_set?(cached: false)).to be(false)
  end

  it "provisions a spare runner when force is true even if the project has hit spending cutoff" do
    Strand.create_with_id(github_runner, prog: "Github::GithubRunnerNexus", label: "start")
    github_runner.project.update(cutoff_at: Time.now)

    expect {
      expect(github_runner.provision_spare_runner(force: true)).to be_a(described_class)
    }.to change(described_class, :count).from(1).to(2)
    expect(github_runner.spare_runner_provisioned_set?(cached: false)).to be(true)
  end

  it "provisions a spare runner regardless of the semaphore when force is true" do
    Strand.create_with_id(github_runner, prog: "Github::GithubRunnerNexus", label: "start")
    github_runner.incr_spare_runner_provisioned

    expect {
      expect(github_runner.provision_spare_runner(force: true)).to be_a(described_class)
    }.to change(described_class, :count).from(1).to(2)
  end

  describe "#destroy" do
    def deleted_records
      DeletedRecord.where(model_name: "GithubRunner", record_id: github_runner.id)
    end

    it "does not create a DeletedRecord is skip_deleted_record is set" do
      github_runner.skip_deleted_record!
      github_runner.destroy
      expect(deleted_records.count).to eq(0)
    end

    it "creates a DeletedRecord by default" do
      github_runner.destroy
      expect(deleted_records.count).to eq(1)
    end
  end

  describe "#workflow_run_create_date" do
    let(:today) { Time.now.utc.to_date }
    let(:repository) { GithubRepository.create(installation_id: github_runner.installation_id, name: "test-repo") }

    before do
      github_runner.update(repository_id: repository.id, run_id: 456, run_attempt: 2)
    end

    def create_active_run(create_date)
      GithubActiveWorkflowRun.create(installation_id: github_runner.installation_id, repository_id: repository.id, create_date:, repository_name: "test-repo", run_id: 456, run_attempt: 2, head_branch: "main", head_repository_full_name: "test-repo", event: "push", status: "in_progress", display_title: "CI", commit_message: "cm", actor_login: "al", cache_scope: "main")
    end

    def create_completed_run(create_date, run_attempt: 2)
      GithubCompletedWorkflowRun.create_partition(create_date) unless GithubCompletedWorkflowRun.partition_days.include?(create_date)
      GithubCompletedWorkflowRun.insert(repository_id: repository.id, run_id: 456, run_attempt:, create_date:, installation_id: github_runner.installation_id, created_at: Time.now, run_started_at: Time.now, completed_at: Time.now, event: "push", status: "completed", conclusion: "success", display_title: "CI", actor_login: "al", duration: 90)
    end

    it "returns nil if there is no active or completed workflow run" do
      create_completed_run(today, run_attempt: 1)
      expect(github_runner.workflow_run_create_date).to be_nil
    end

    it "returns the create date of the active workflow run, preferring it to a completed workflow run" do
      create_active_run(today - 30)
      create_completed_run(today)
      expect(github_runner.workflow_run_create_date).to eq(today - 30)
    end

    it "returns the create date of a completed workflow run created in the last 7 days" do
      create_completed_run(today - 5)
      expect(github_runner.workflow_run_create_date).to eq(today - 5)
    end

    it "returns nil if the completed workflow run was created more than 7 days ago" do
      create_completed_run(today - 8)
      expect(github_runner.workflow_run_create_date).to be_nil
    end
  end

  describe "#duration" do
    it "returns nil until the runner is ready and its job has started" do
      expect(github_runner.duration).to be_nil
      github_runner.update(ready_at: Time.now)
      expect(github_runner.duration).to be_nil
    end

    it "counts from the later of the ready time and the job start until the runner completed" do
      now = Time.at(Time.now.to_i)
      github_runner.update(ready_at: now - 60, job_started_at: now - 50, completed_at: now - 4.5)
      expect(github_runner.duration).to eq 46
      github_runner.update(ready_at: now - 40)
      expect(github_runner.duration).to eq 36
    end

    it "counts until now while the runner has not completed" do
      now = Time.at(Time.now.to_i)
      github_runner.update(ready_at: now - 60, job_started_at: now - 50)
      expect(Time).to receive(:now).and_return(now)
      expect(github_runner.duration).to eq 50
    end
  end

  describe "workflow job info accessors" do
    let(:columns) { [:job_id, :run_id, :head_branch, :workflow_name, :job_name, :job_created_at, :job_started_at, :job_completed_at, :status, :conclusion] }

    it "returns nil when neither the column nor workflow_job is set" do
      expect(github_runner.workflow_job).to be_nil
      expect(columns.map { github_runner.send(it) }).to all(be_nil)
      expect(github_runner.has_workflow_job_info?).to be false
    end

    it "prefers the column over workflow_job" do
      github_runner.update(job_id: 10, run_id: 20, head_branch: "dev", workflow_name: "Build", job_name: "lint", job_created_at: Time.utc(2026, 9, 2, 10), job_started_at: Time.utc(2026, 9, 2, 10, 1), job_completed_at: Time.utc(2026, 9, 2, 10, 4), status: "in_progress", conclusion: "failure", workflow_job: {"id" => 1, "run_id" => 2, "head_branch" => "main", "workflow_name" => "CI", "name" => "test", "created_at" => "2026-09-01T10:00:00Z", "started_at" => "2026-09-01T10:01:00Z", "completed_at" => "2026-09-01T10:05:00Z", "status" => "completed", "conclusion" => "success"})
      github_runner.refresh
      expect(columns.map { github_runner.send(it) }).to eq([10, 20, "dev", "Build", "lint", Time.utc(2026, 9, 2, 10), Time.utc(2026, 9, 2, 10, 1), Time.utc(2026, 9, 2, 10, 4), "in_progress", "failure"])
    end
  end

  describe ".alien_metrics_targets" do
    def create_runner(location_id, installation, ready_at: Time.now)
      described_class.create(repository_name: "repo", label: "ubicloud", vm_id: create_vm(location_id:).id, location_id:, installation_id: installation.id, ready_at:)
    end

    it "returns the ready AWS and GCP runners of projects with runner metrics, except those whose collection stopped" do
      provider_project_id = Project.create(name: "providers").id
      aws_location = Location.create(name: "eu-central-1", provider: "aws", project_id: provider_project_id, display_name: "aws-eu-central-1", ui_name: "AWS Frankfurt", visible: true)
      gcp_location = Location.create(name: "gcp-europe-west3", provider: "gcp", project_id: provider_project_id, display_name: "gcp-europe-west3", ui_name: "GCP Frankfurt", visible: false)
      expect(Config).to receive(:github_runner_aws_location_id).and_return(aws_location.id)
      expect(Config).to receive(:github_runner_gcp_location_id).and_return(gcp_location.id)
      metrics_project = Project.create(name: "metrics")
      metrics_project.set_ff_github_runner_metrics(true)
      metrics_installation = GithubInstallation.create(installation_id: 1, name: "metrics", type: "User", project_id: metrics_project.id)
      other_installation = GithubInstallation.create(installation_id: 2, name: "other", type: "User", project_id: Project.create(name: "other").id)
      aws_target = create_runner(aws_location.id, metrics_installation)
      Strand.create_with_id(aws_target, prog: "Github::GithubRunnerNexus", label: "wait")
      aws_target.incr_skip_deregistration
      gcp_target = create_runner(gcp_location.id, metrics_installation)
      create_runner(aws_location.id, metrics_installation, ready_at: nil)
      create_runner(Location::HETZNER_FSN1_ID, metrics_installation)
      create_runner(aws_location.id, other_installation)
      stopped = create_runner(aws_location.id, metrics_installation)
      Strand.create_with_id(stopped, prog: "Github::GithubRunnerNexus", label: "wait")
      stopped.incr_stop_metrics

      expect(described_class.alien_metrics_targets.select_order_map(:id)).to eq([aws_target.id, gcp_target.id].sort)
    end
  end

  describe "metrics export" do
    let(:ssh_session) { Net::SSH::Connection::Session.allocate }
    let(:tsdb_client) { VictoriaMetrics::Client.new(endpoint: "http://victoria-metrics.test") }
    let(:read_command) { %q(tr -d '\0' < /run/ubicloud-metrics/ring | awk -F '[:,]' -v last=2 '/^\{"seq":/ && $2 > last { sub(/ +$/, ""); print }') }
    let(:import_url) { %r{\Ahttp://victoria-metrics\.test/api/v1/import/prometheus\?timestamp=\d+\z} }

    def line(seq, time)
      metrics = GithubRunnerMetrics::Entry::METRICS.to_h { |metric| [metric, (metric == "runner_queue_ldavg_1") ? 0.5 : 0] }
      JSON.generate({"seq" => seq, "time" => time}.merge(metrics))
    end

    it "exports to the runner metrics project" do
      project_id = Project.generate_uuid
      expect(Config).to receive(:github_runner_metrics_project_id).and_return(project_id)

      expect(github_runner.metrics_config).to eq({project_id:})
    end

    def expect_read
      expect(github_runner.vm.sshable).to receive(:_cmd).with(read_command, session: ssh_session, timeout: 10, max_output: 524288, log: false)
    end

    def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def stub_import(status: 204)
      stub_request(:post, import_url).to_return(status:)
    end

    def expect_stopped(reason)
      expect(Clog).to receive(:emit).with("Stopped collecting runner metrics", {runner_metrics_stopped: {ubid: github_runner.ubid, reason:}}).and_call_original
    end

    def ring_at(last_seq, read_at: nil)
      github_runner.ring_state.merge!(last_seq:, read_at:)
      {ssh_session:}
    end

    it "reads as many samples at first as the guest can have written since the VM was created, connecting on the first export" do
      session = github_runner.init_metrics_export_session
      expect(session).to eq({ssh_session: nil})
      expect(github_runner.vm.sshable).to receive(:start_fresh_session).and_return(ssh_session)
      github_runner.vm.update(created_at: Time.now - 126 * 14)
      time = Time.now.to_i
      ring = (1..128).map { "#{line(it, time)}\n" }.join
      expect(github_runner.vm.sshable).to receive(:_cmd).with(read_command.sub("last=2", "last=0"), session: ssh_session, timeout: 10, max_output: 524288, log: false).and_return(ring)
      stub_import

      expect(github_runner.export_metrics(session:, tsdb_client:)).to eq(128 * 16)
      expect(session).to eq({ssh_session:})
      expect(github_runner.ring_state.except(:read_at)).to eq({last_seq: 128, failures: 0, stopped: false})
    end

    it "imports the ring's new samples and remembers the newest seq" do
      time = Time.now.to_i
      expect_read.and_return("#{line(3, time)}\n")
      labels = "ubicloud_resource_id=\"#{github_runner.ubid}\",vm=\"#{github_runner.vm.ubid}\""
      samples = GithubRunnerMetrics::Entry::METRICS.map { |metric| "#{metric}{#{labels}} #{(metric == "runner_queue_ldavg_1") ? 0.5 : 0} #{time * 1000}\n" }.join
      import = stub_request(:post, import_url)
        .with { Zlib.gunzip(it.body) == samples }
        .to_return(status: 204)

      expect(github_runner.export_metrics(session: ring_at(2), tsdb_client:)).to eq(16)
      expect(import).to have_been_requested
      expect(github_runner.ring_state[:last_seq]).to eq(3)
    end

    it "keeps the ring's position and stop when monitor renews the session" do
      github_runner.ring_state.merge!(last_seq: 7, stopped: true)

      expect(github_runner.export_metrics(session: github_runner.init_metrics_export_session, tsdb_client:)).to eq(0)
      expect(github_runner.ring_state.slice(:last_seq, :stopped)).to eq({last_seq: 7, stopped: true})
    end

    it "exports nothing once the VM is gone" do
      github_runner.update(vm_id: nil, location_id: nil)

      expect(github_runner.export_metrics(session: github_runner.init_metrics_export_session, tsdb_client:)).to eq(0)
    end

    it "reads nothing when there is no VictoriaMetrics to import it into" do
      expect(Clog).to receive(:emit).with("VictoriaMetrics server is not configured for GitHub runner metrics.").and_call_original

      expect(github_runner.export_metrics(session: github_runner.init_metrics_export_session, tsdb_client: nil)).to eq(0)
    end

    it "keeps the seq when the ring has no new samples" do
      expect_read.and_return("")

      expect(github_runner.export_metrics(session: ring_at(2), tsdb_client:)).to eq(0)
      expect(github_runner.ring_state[:last_seq]).to eq(2)
    end

    it "reads the ring again when a line is invalid, as the guest's write can tear it" do
      expect_read.twice.and_return("{\"seq\":3,\n", "#{line(3, Time.now.to_i)}\n")
      stub_import

      expect(github_runner.export_metrics(session: ring_at(2), tsdb_client:)).to eq(16)
    end

    it "stops collecting for good from a runner whose ring still has invalid data when read again" do
      Strand.create_with_id(github_runner, prog: "Github::GithubRunnerNexus", label: "wait")
      expect_read.twice.and_return("{\"seq\":3}\n")
      expect(ssh_session).to receive(:shutdown!)
      expect_stopped("ring line does not have the expected keys")
      session = ring_at(2)

      2.times { expect(github_runner.export_metrics(session:, tsdb_client:)).to eq(0) }
      expect(session).to eq({})
      expect(github_runner.ring_state.slice(:last_seq, :stopped)).to eq({last_seq: 2, stopped: true})
      expect(github_runner.stop_metrics_set?(cached: false)).to be true
    end

    it "stops collecting for good from a runner that sends too much" do
      Strand.create_with_id(github_runner, prog: "Github::GithubRunnerNexus", label: "wait")
      expect_read.and_raise(Sshable::SshOutputTooLarge, "command output is larger than 524288 bytes")
      expect(ssh_session).to receive(:shutdown!)
      expect_stopped("command output is larger than 524288 bytes")
      session = ring_at(2)

      2.times { expect(github_runner.export_metrics(session:, tsdb_client:)).to eq(0) }
      expect(github_runner.ring_state[:stopped]).to be true
      expect(github_runner.stop_metrics_set?(cached: false)).to be true
    end

    it "stops collecting from a runner that writes more than it should since the last read" do
      time = Time.now.to_i
      expect_read.and_return((3..5).map { "#{line(it, time)}\n" }.join)
      stub_import
      session = ring_at(2, read_at: clock - 15)
      expect(github_runner.export_metrics(session:, tsdb_client:)).to eq(48)

      github_runner.ring_state[:read_at] -= 15
      expect(github_runner.vm.sshable).to receive(:_cmd).with(read_command.sub("last=2", "last=5"), session: ssh_session, timeout: 10, max_output: 524288, log: false).and_return((6..9).map { "#{line(it, time)}\n" }.join).twice
      expect(ssh_session).to receive(:shutdown!)
      expect_stopped("4 new samples, more than 3")
      expect(github_runner.export_metrics(session:, tsdb_client:)).to eq(0)
    end

    it "stops collecting from a runner whose ring has more samples at first than it can have written since the VM was created" do
      github_runner.vm.update(created_at: Time.now - 60)
      time = Time.now.to_i
      expect_read.twice.and_return((3..9).map { "#{line(it, time)}\n" }.join)
      expect(ssh_session).to receive(:shutdown!)
      expect_stopped("7 new samples, more than 6")

      expect(github_runner.export_metrics(session: ring_at(2), tsdb_client:)).to eq(0)
    end

    it "reads the ring at most every 15 seconds, as the guest writes a sample that often" do
      session = ring_at(2, read_at: clock - 14)
      expect(github_runner.export_metrics(session:, tsdb_client:)).to eq(0)

      github_runner.ring_state[:read_at] -= 1
      expect_read.and_return("")
      expect(github_runner.export_metrics(session:, tsdb_client:)).to eq(0)
    end

    {
      "does not answer" => Sshable::SshTimeout.new("read", "", "", nil, nil),
      "fails the read" => Sshable::SshError.new("read", "", "", 1, nil),
      "drops the connection" => IOError.new("closed stream"),
    }.each do |behavior, error|
      it "stops collecting from a runner that #{behavior} 3 times in a row" do
        expect(github_runner.vm.sshable).to receive(:start_fresh_session).and_return(ssh_session).twice
        expect_read.exactly(3).times.and_raise(error)
        expect(ssh_session).to receive(:shutdown!).exactly(3).times
        expect_stopped(error.message)
        session = ring_at(2)

        4.times { expect(github_runner.export_metrics(session:, tsdb_client:)).to eq(0) }
        expect(github_runner.ring_state.except(:read_at)).to eq({last_seq: 2, failures: 3, stopped: true})
      end
    end

    it "counts failures in a row only" do
      stub_import
      expect(github_runner.vm.sshable).to receive(:start_fresh_session).and_return(ssh_session).twice
      expect(ssh_session).to receive(:shutdown!).twice
      expect_read.exactly(3).times.and_invoke(proc { raise IOError, "closed stream" }, proc { raise IOError, "closed stream" }, proc { "#{line(3, Time.now.to_i)}\n" })
      session = ring_at(2)

      3.times { github_runner.export_metrics(session:, tsdb_client:) }
      expect(github_runner.ring_state.except(:read_at)).to eq({last_seq: 3, failures: 0, stopped: false})
    end

    it "counts failing to connect to a runner as a failed read" do
      expect(github_runner.vm.sshable).to receive(:start_fresh_session).and_raise(Errno::ECONNREFUSED)
      session = github_runner.init_metrics_export_session

      expect(github_runner.export_metrics(session:, tsdb_client:)).to eq(0)
      expect(session).to eq({})
      expect(github_runner.ring_state.except(:read_at)).to eq({last_seq: 0, failures: 1, stopped: false})
    end

    it "stops collecting quietly once the VM is gone" do
      expect_read.and_raise(IOError, "closed stream")
      expect(ssh_session).to receive(:shutdown!)
      expect(Clog).not_to receive(:emit)
      github_runner.vm.destroy

      expect(github_runner.export_metrics(session: ring_at(2), tsdb_client:)).to eq(0)
      expect(github_runner.ring_state.except(:read_at)).to eq({last_seq: 2, failures: 1, stopped: true})
    end

    it "exports only while a slot is free, and frees its slot even when it fails" do
      slots = GithubRunnerMetrics::ALIEN_EXPORT_SLOTS
      taken = Array.new(slots.size) { slots.pop }
      session = ring_at(2)
      expect(github_runner.export_metrics(session:, tsdb_client:)).to eq(0)

      slots.push(taken.pop)
      expect_read.and_return("#{line(3, Time.now.to_i)}\n")
      stub_import(status: 500)
      expect { github_runner.export_metrics(session:, tsdb_client:) }.to raise_error(VictoriaMetrics::ClientError)
      expect(slots.size).to eq(1)
    ensure
      taken.each { slots.push(it) }
    end
  end
end
