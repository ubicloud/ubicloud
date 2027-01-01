# frozen_string_literal: true

require_relative "../lib/ember_vm"
require_relative "../lib/slot"
require "tmpdir"

RSpec.describe EmberVm do
  subject(:vm) { described_class.new(slot, ch_version: "53.0") }

  let(:slot) { Slot.new(0, ip6_block: "2a01:4f8:120:9208:2::/79") }

  it "derives its paths and its binary from the slot and the version" do
    expect(vm.api_sock).to eq("/vm/emslot0000/ch-api.sock")
    expect(vm.serial_log).to eq("/vm/emslot0000/serial.log")
    expect(vm.unit).to eq("emslot0000.service")
    expect(vm.ch_bin).to eq("/opt/cloud-hypervisor/v53.0/cloud-hypervisor")
    expect(vm.snapshot_dir).to eq("/vm/emslot0000/snapshot")
  end

  describe "#unit_text" do
    it "gives the VMM the one capability it needs, and no more" do
      written = vm.unit_text("An ember", "--restore x")
      expect(written).to include("AmbientCapabilities=CAP_NET_ADMIN")
      expect(written).to include("CapabilityBoundingSet=CAP_NET_ADMIN")
      expect(written).to include("User=emslot0000")
      expect(written).to include("NetworkNamespacePath=/var/run/netns/emslot0000")
      expect(written).to include("ExecStart=/opt/cloud-hypervisor/v53.0/cloud-hypervisor -v --restore x")
    end
  end

  describe "#boot" do
    it "cold boots from the root image with no data disk" do
      allow(vm).to receive_messages(clean_paths: nil, wait_api: nil)
      allow(FileUtils).to receive(:rm_f)
      written = nil
      expect(TransientUnit).to receive(:start).with("emslot0000.service", anything) { |_name, content| written = content }
      vm.boot(root_image: "/images/root.raw", memory_mib: 384, vcpus: 1)
      expect(written).to include("/images/root.raw")
      expect(written).to include("size=384M")
      expect(written).to include("num_queues=2")
      # Nothing in the guest listens for the host.
      expect(written).not_to include("--vsock")
    end
  end

  describe "the cloud-hypervisor API" do
    it "sends no body for an action that takes none" do
      # cloud-hypervisor answers 400 when an action that takes no body is
      # given one, which is how vm.pause was broken.
      request = capture_request { vm.pause_vm }
      expect(request).to start_with("PUT /api/v1/vm.pause HTTP/1.1")
      expect(request).not_to include("Content-Length")
      expect(request).to end_with("\r\n\r\n")
    end

    it "sends a body for an action that takes one" do
      request = capture_request { vm.send(:api_put, "/api/v1/vm.snapshot", {"destination_url" => "file:///t"}) }
      expect(request).to include("Content-Type: application/json")
      body = request.split("\r\n\r\n", 2).last
      expect(JSON.parse(body)).to eq({"destination_url" => "file:///t"})
    end

    it "raises when cloud-hypervisor refuses" do
      expect { capture_request(status: "400 Bad Request", body: '["Bad Request"]') { vm.pause_vm } }
        .to raise_error(RuntimeError, /returned 400/)
    end

    it "pings the VMM over the socket" do
      request = capture_request(status: "200 OK", body: "{}") { expect(vm.wait_api).to be true }
      expect(request).to start_with("GET /api/v1/vmm.ping HTTP/1.1")
    end

    it "treats an unreachable socket as no answer" do
      expect(UNIXSocket).to receive(:new).and_raise(Errno::ENOENT)
      expect(vm.send(:api_get, "/api/v1/vmm.ping")).to eq([nil, nil])
    end
  end

  describe "#snapshot" do
    it "has the slot user make a fresh directory, and snapshots into it" do
      expect(vm).to receive(:_run_command).with("runuser", "-u", "emslot0000", "--", "rm", "-rf", "/vm/emslot0000/snapshot").ordered
      expect(vm).to receive(:_run_command).with("runuser", "-u", "emslot0000", "--", "mkdir", "/vm/emslot0000/snapshot").ordered
      expect(vm).to receive(:api_put).with("/api/v1/vm.snapshot", {"destination_url" => "file:///vm/emslot0000/snapshot"}).ordered
      vm.snapshot
    end
  end

  describe "#save_snapshot" do
    around do |example|
      Dir.mktmpdir do |dir|
        @snapshot = File.join(dir, "snapshot")
        @template = File.join(dir, "templates", "ct1")
        Dir.mkdir(@snapshot)
        File.write(File.join(@snapshot, "memory-ranges"), "memory")
        File.write(File.join(@snapshot, "config.json"), "{}")
        File.chmod(0o600, File.join(@snapshot, "memory-ranges"))
        example.run
      end
    end

    before do
      allow(vm).to receive(:snapshot_dir).and_return(@snapshot)
      allow(vm).to receive(:_run_command)
    end

    it "copies the snapshot where every slot can read it and none can change it, then removes it from the slot" do
      expect(vm).to receive(:_run_command).with("runuser", "-u", "emslot0000", "--", "rm", "-rf", @snapshot)
      vm.save_snapshot(@template)
      expect(Dir.children(@template).sort).to eq(["config.json", "memory-ranges"])
      expect(File.read(File.join(@template, "memory-ranges"))).to eq("memory")
      expect(File.stat(File.join(@template, "memory-ranges")).mode & 0o777).to eq(0o644)
    end

    it "does not follow a link the slot user left in the snapshot" do
      File.symlink("/etc/hostname", File.join(@snapshot, "state.json"))
      expect { vm.save_snapshot(@template) }.to raise_error(Errno::ELOOP)
      expect(File.exist?(File.join(@template, "state.json"))).to be false
    end

    it "does not wait on a FIFO the slot user left in the snapshot" do
      File.mkfifo(File.join(@snapshot, "a-fifo"))
      expect { vm.save_snapshot(@template) }.to raise_error(RuntimeError, "a-fifo in the snapshot is not a regular file")
    end

    it "refuses anything in the snapshot that is not a regular file" do
      Dir.mkdir(File.join(@snapshot, "nested"))
      expect { vm.save_snapshot(@template) }.to raise_error(RuntimeError, "nested in the snapshot is not a regular file")
    end

    it "does not follow a snapshot directory the slot user swapped for a link" do
      FileUtils.mv(@snapshot, "#{@snapshot}.real")
      File.symlink("#{@snapshot}.real", @snapshot)
      expect { vm.save_snapshot(@template) }.to raise_error(Errno::ELOOP)
    end

    it "refuses a snapshot that is not a directory" do
      FileUtils.rm_rf(@snapshot)
      File.write(@snapshot, "")
      expect { vm.save_snapshot(@template) }.to raise_error(RuntimeError, "#{@snapshot} is not a directory")
    end
  end

  describe "#wait_serial" do
    around do |example|
      Dir.mktmpdir do |dir|
        @serial = File.join(dir, "serial.log")
        example.run
      end
    end

    before do
      allow(vm).to receive(:serial_log).and_return(@serial)
      allow(vm).to receive(:sleep)
    end

    it "returns once the guest has printed the marker" do
      File.write(@serial, "boot noise\nCELL-TEMPLATE-READY\n")
      expect(vm.wait_serial("CELL-TEMPLATE-READY", timeout: 10)).to be true
    end

    it "keeps reading until the marker appears" do
      expect(vm).to receive(:sleep).with(0.1) { File.write(@serial, "CELL-TEMPLATE-READY") }
      expect(vm.wait_serial("CELL-TEMPLATE-READY", timeout: 10)).to be true
    end

    it "reads an empty serial log as nothing printed yet" do
      File.write(@serial, "")
      expect(vm).to receive(:sleep).with(0.1) { File.write(@serial, "CELL-TEMPLATE-READY") }
      expect(vm.wait_serial("CELL-TEMPLATE-READY", timeout: 10)).to be true
    end

    it "does not follow a link the slot user put in place of the serial log" do
      File.symlink("/etc/hostname", @serial)
      expect { vm.wait_serial("CELL-TEMPLATE-READY", timeout: 10) }.to raise_error(Errno::ELOOP)
    end

    it "does not wait on a FIFO the slot user put in place of the serial log" do
      File.mkfifo(@serial)
      expect { vm.wait_serial("CELL-TEMPLATE-READY", timeout: 10) }.to raise_error(RuntimeError, "#{@serial} is not a regular file")
    end

    it "reads only what is new, and finds a marker split across two reads" do
      stub_const("EmberVm::SERIAL_READ_LIMIT", 24)
      File.write(@serial, "boot noise, more noise, and more, CELL-TEMPLATE-READY")
      expect(vm).to receive(:sleep).at_least(:once)
      expect(vm.wait_serial("CELL-TEMPLATE-READY", timeout: 10)).to be true
    end

    it "gives up on a guest that never prints it" do
      File.write(@serial, "boot noise")
      expect { vm.wait_serial("CELL-TEMPLATE-READY", timeout: 0) }.to raise_error(/never printed CELL-TEMPLATE-READY/)
    end
  end

  describe "#shutdown" do
    before do
      allow(FileUtils).to receive(:rm_f)
      allow(vm).to receive(:_run_command)
    end

    it "asks the VMM to exit, waits for it, and stops the unit" do
      expect(vm).to receive(:api_put).with("/api/v1/vmm.shutdown")
      expect(vm).to receive(:running?).and_return(false)
      expect(vm).to receive(:_run_command).with("systemctl", "stop", "emslot0000.service")
      vm.shutdown
    end

    it "stops the unit anyway when the API will not answer" do
      expect(vm).to receive(:api_put).and_raise("no socket")
      expect(vm).to receive(:running?).and_return(false)
      expect(vm).to receive(:_run_command).with("systemctl", "stop", "emslot0000.service")
      vm.shutdown
    end

    it "waits while the VMM is still running" do
      expect(vm).to receive(:api_put)
      still_running = [true, false]
      allow(vm).to receive(:running?) { still_running.shift }
      allow(vm).to receive(:sleep)
      expect(vm).to receive(:_run_command).with("systemctl", "stop", "emslot0000.service")
      vm.shutdown
      expect(still_running).to be_empty
    end

    it "gives up waiting rather than hanging on a VMM that will not go" do
      expect(vm).to receive(:api_put)
      allow(vm).to receive(:running?).and_return(true)
      expect(vm).to receive(:monotonic).and_return(0, 100)
      expect(vm).to receive(:_run_command).with("systemctl", "stop", "emslot0000.service")
      vm.shutdown
    end

    it "does not mind systemctl failing" do
      allow(vm).to receive_messages(api_put: nil, running?: false)
      expect(vm).to receive(:_run_command).and_raise(CommandFail.new("no unit", "", ""))
      expect { vm.shutdown }.not_to raise_error
    end
  end

  describe "#running?" do
    it "asks systemd" do
      expect(vm).to receive(:_run_command).with("systemctl", "is-active", "--quiet", "emslot0000.service")
      expect(vm).to be_running
    end

    it "is false when the unit is not active" do
      expect(vm).to receive(:_run_command).and_raise(CommandFail.new("inactive", "", ""))
      expect(vm).not_to be_running
    end
  end

  describe "waiting" do
    it "returns once the API answers" do
      expect(vm).to receive(:api_get).and_return([200, ""])
      expect(vm.wait_api).to be true
    end

    it "gives up on an API that never answers" do
      allow(vm).to receive(:api_get).and_return([nil, nil])
      expect { vm.wait_api(timeout: 0) }.to raise_error(RuntimeError, /never answered/)
    end

    it "keeps polling until the API comes up" do
      replies = [[nil, nil], [200, ""]]
      allow(vm).to receive(:api_get) { replies.shift }
      expect(vm.wait_api).to be true
      expect(replies).to be_empty
    end
  end

  describe "reading a response" do
    let(:socket) { instance_double(UNIXSocket, close: nil) }

    it "gives up when the socket goes quiet" do
      expect(IO).to receive(:select).and_return(nil)
      expect(vm.send(:read_http, socket)).to eq([nil, nil])
    end

    it "stops when the peer hangs up mid-response" do
      allow(IO).to receive(:select).and_return([socket])
      expect(socket).to receive(:read_nonblock).and_return(nil)
      expect(vm.send(:read_http, socket)).to eq([nil, nil])
    end

    it "gives up on a response that takes too long in all" do
      allow(IO).to receive(:select).and_return([socket])
      allow(socket).to receive(:read_nonblock).and_return("x")
      times = [0, 10, 20, 31]
      allow(vm).to receive(:monotonic) { times.shift || 31 }
      expect(vm.send(:read_http, socket)).to eq([nil, nil])
    end

    it "gives up on a response too large to be the VMM's" do
      stub_const("EmberVm::API_RESPONSE_LIMIT", 4)
      allow(IO).to receive(:select).and_return([socket])
      allow(socket).to receive(:read_nonblock).and_return("HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n")
      expect(vm.send(:read_http, socket)).to eq([nil, nil])
    end

    it "goes round again when the socket says it has nothing yet" do
      allow(IO).to receive(:select).and_return([socket])
      chunks = [:wait_readable, "HTTP/1.1 204 No Content\r\n\r\n"]
      allow(socket).to receive(:read_nonblock) { chunks.shift }
      expect(vm.send(:read_http, socket)).to eq([204, ""])
      expect(chunks).to be_empty
    end

    it "keeps reading until the whole body has arrived" do
      allow(IO).to receive(:select).and_return([socket])
      chunks = ["HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nab", "cd"]
      allow(socket).to receive(:read_nonblock) { chunks.shift }
      expect(vm.send(:read_http, socket)).to eq([200, "abcd"])
      expect(chunks).to be_empty
    end
  end

  describe "#clean_paths" do
    it "clears the sockets a previous run left behind" do
      expect(FileUtils).to receive(:rm_f).with("/vm/emslot0000/ch-api.sock")
      expect(FileUtils).to receive(:rm_f).with("/vm/emslot0000/ch-api.sock.lock")
      expect(FileUtils).to receive(:mkdir_p).with("/vm/emslot0000")
      vm.clean_paths
    end
  end

  # Serve one canned HTTP response over a unix socket and return the request
  # the VM sent, so the framing itself is checked rather than mocked.
  def capture_request(status: "204 No Content", body: "")
    Dir.mktmpdir do |dir|
      path = File.join(dir, "api.sock")
      server = UNIXServer.new(path)
      allow(vm).to receive(:api_sock).and_return(path)
      request = nil
      thread = Thread.new do
        conn = server.accept
        request = conn.readpartial(65_536)
        response = "HTTP/1.1 #{status}\r\n"
        response << "Content-Length: #{body.bytesize}\r\n\r\n#{body}" unless body.empty?
        response << "\r\n" if body.empty?
        conn.write(response)
        conn.close
      end
      begin
        yield
      ensure
        thread.join(5)
        server.close
      end
      request
    end
  end
end
