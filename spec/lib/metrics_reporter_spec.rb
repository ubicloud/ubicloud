# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe MetricsReporter do
  let(:reporter) { described_class.new(name: "api", metrics: ApiMetrics, project_id: nil, interval: @interval || 15) }

  after do
    expect(reporter.shutdown!).to be_nil
  end

  it "#shutdown! works if the thread hasn't been started" do
    expect(reporter.shutdown!).to be_nil
  end

  it "#shutdown! works if the thread has been started" do
    thread = reporter.run_thread
    expect(reporter.shutdown!).to be_nil
    expect(thread.alive?).to be false
    expect(thread.value).to be true
  end

  it "#shutdown! stops waiting for the thread after the shutdown timeout" do
    blocked = Queue.new
    custom = described_class.new(name: "api", metrics: ApiMetrics, project_id: nil, interval: 0, shutdown_timeout: 0.05)
    expect(custom).to receive(:report).at_least(:once) { blocked.pop }
    thread = custom.run_thread
    expect(custom.shutdown!).to be_nil
    expect(thread.alive?).to be true
  ensure
    blocked << true
    thread&.join(1)
  end

  it "#run_thread emits if run method fails" do
    expect(reporter).to receive(:run).and_raise(RuntimeError)
    expect(Clog).to receive(:emit).with("api metrics reporter thread exiting due to unexpected error", Hash).and_call_original
    thread = reporter.run_thread
    expect(thread.join(1).value).to be false
  end

  it "#run reports once per tick until shutdown, then a final time" do
    @interval = 0
    count = 0
    expect(reporter).to receive(:report).exactly(3).times do
      count += 1
      reporter.shutdown_queue.push(true) if count == 2
    end
    reporter.run
  end

  it "#report skips reporting when VictoriaMetrics is not configured" do
    expect(Clog).to receive(:emit).with("api metrics report skipped because VictoriaMetrics is not configured").and_call_original
    expect(reporter.report).to be_nil
  end

  it "#report imports the rendered registry with an instance label" do
    expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return("https://vm.example")
    client = instance_double(VictoriaMetrics::Client)
    expect(VictoriaMetrics::Client).to receive(:new).with(endpoint: "https://vm.example").and_return(client)
    expect(client).to receive(:import_prometheus) do |scrape, extra_labels|
      expect(scrape.time).to be_a Time
      expect(scrape.samples).to include "http_request_duration_seconds"
      expect(extra_labels).to eq({instance: Socket.gethostname})
    end
    reporter.report
  end

  it "#report logs its timings and size on the first report and every 20th after" do
    expect(Config).to receive(:victoria_metrics_endpoint_override).exactly(42).times.and_return("https://vm.example")
    client = instance_double(VictoriaMetrics::Client)
    allow(VictoriaMetrics::Client).to receive(:new).with(endpoint: "https://vm.example").and_return(client)
    allow(client).to receive(:import_prometheus)
    metrics = Object.new
    def metrics.render = "a 1\nb 2\n"
    custom = described_class.new(name: "api", metrics:, project_id: nil)
    logged = []
    expect(Clog).to receive(:emit).with("api metrics report finished", Hash).twice do |_, data|
      logged << data[:metrics_report]
    end
    21.times { custom.report }
    expect(logged.map { it[:count] }).to eq [1, 21]
    expect(logged.first).to include(bytes: 8, lines: 2)
    expect(logged.first.values_at(:lookup_duration, :render_duration, :import_duration)).to all(be_a(Float))
  end

  it "#report uses the instance keyword argument for the instance label" do
    custom = described_class.new(name: "api", metrics: ApiMetrics, project_id: nil, instance: "spec-instance")
    expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return("https://vm.example")
    client = instance_double(VictoriaMetrics::Client)
    expect(VictoriaMetrics::Client).to receive(:new).with(endpoint: "https://vm.example").and_return(client)
    expect(client).to receive(:import_prometheus) do |_scrape, extra_labels|
      expect(extra_labels).to eq({instance: "spec-instance"})
    end
    custom.report
  ensure
    custom.shutdown!
  end

  it "#report uses the name keyword argument in log messages" do
    custom = described_class.new(name: "respirate", metrics: ApiMetrics, project_id: nil)
    expect(Clog).to receive(:emit).with("respirate metrics report skipped because VictoriaMetrics is not configured").and_call_original
    expect(custom.report).to be_nil
  ensure
    custom.shutdown!
  end

  it "#report emits and continues when the client fails" do
    expect(Config).to receive(:victoria_metrics_endpoint_override).twice.and_return("https://vm.example")
    client = instance_double(VictoriaMetrics::Client)
    expect(VictoriaMetrics::Client).to receive(:new).with(endpoint: "https://vm.example").and_return(client)
    expect(client).to receive(:import_prometheus).and_raise(VictoriaMetrics::ClientError.new("boom"))
    expect(Clog).to receive(:emit).with("api metrics report failed", Hash).and_call_original
    expect(reporter.report).to be_nil
  end

  it "#report uses the VictoriaMetrics resource of the project keyword argument" do
    project_id = Project.generate_uuid
    custom = described_class.new(name: "api", metrics: ApiMetrics, project_id:)
    expect(VictoriaMetricsResource).to receive(:client_for_project).with(project_id).and_return(nil)
    expect(custom.report).to be_nil
  ensure
    custom.shutdown!
  end

  it "#report falls back to the VictoriaMetrics service project's resource when the project keyword argument is nil" do
    service_project = Project.create(name: "victoria-metrics-service")
    vmr = VictoriaMetricsResource.create(
      name: "victoria-metrics",
      admin_user: "victoria-admin",
      admin_password: "dummy-password",
      target_vm_size: "standard-2",
      target_storage_size_gib: 128,
      retention_days: 31,
      root_cert_1: "dummy-root-cert-1",
      root_cert_2: "dummy-root-cert-2",
      project_id: service_project.id,
      location_id: Location::HETZNER_FSN1_ID,
    )
    VictoriaMetricsServer.create(victoria_metrics_resource_id: vmr.id, vm_id: create_vm.id, is_representative: true)
    allow(Config).to receive(:victoria_metrics_service_project_id).and_return(service_project.id)
    client = instance_double(VictoriaMetrics::Client)
    expect(VictoriaMetrics::Client).to receive(:new).and_return(client)
    expect(client).to receive(:import_prometheus)
    reporter.report
  end

  it "#report emits and continues when the client database lookup fails" do
    expect(VictoriaMetricsResource).to receive(:client_for_project).and_raise(Sequel::DatabaseConnectionError)
    expect(Clog).to receive(:emit).with("api metrics report failed", Hash).and_call_original
    expect(reporter.report).to be_nil
  end
end
