# frozen_string_literal: true

require_relative "../lib/slice_setup"
require "tmpdir"

RSpec.describe SliceSetup do
  subject(:slice_setup) { described_class.new(slice_name) }

  let(:slice_name) { "slice_name.slice" }

  describe "#systemd_service" do
    it "returns the correct systemd service path" do
      expect(slice_setup.systemd_service).to eq("/etc/systemd/system/slice_name.slice")
    end
  end

  describe "#prep" do
    it "installs the systemd unit and starts the systemd unit" do
      cpuset = "3-4"
      expect(slice_setup).to receive(:install_systemd_unit).with(cpuset)
      expect(slice_setup).to receive(:start_systemd_unit)
      slice_setup.prep(cpuset)
    end

    it "raises an error if the cpuset is invalid" do
      expect { slice_setup.prep("3-4-5") }.to raise_error("BUG: invalid cpuset")
    end
  end

  describe "#purge" do
    it "stops the systemd unit and removes the systemd service file" do
      expect(slice_setup).to receive(:_run_command).with("systemctl", "stop", "slice_name.slice", expect: [0, 5])
      expect(slice_setup).to receive(:rm_if_exists).with(slice_setup.systemd_service)
      slice_setup.purge
    end
  end

  describe "#install_systemd_unit" do
    it "writes the slice configuration to the systemd service file and leaves no other file behind" do
      Dir.mktmpdir do |dir|
        unit_path = File.join(dir, slice_name)
        expect(slice_setup).to receive(:systemd_service).at_least(:once).and_return(unit_path)
        expect(slice_setup).to receive(:_run_command).with("systemctl", "show", "-p", "FragmentPath", "-p", "NeedDaemonReload", slice_name)
          .and_return("FragmentPath=#{unit_path}\nNeedDaemonReload=no\n")
        slice_setup.install_systemd_unit("3-4")

        expect(File.read(unit_path)).to eq(<<SLICE_CONFIG)
[Unit]
Description=Restricting resouces for virtual machines
Before=slices.target
[Slice]
AllowedCPUs=3-4
SLICE_CONFIG
        expect(Dir.children(dir)).to eq([slice_name])
      end
    end

    it "reloads systemd if it has not seen the new slice file" do
      Dir.mktmpdir do |dir|
        unit_path = File.join(dir, slice_name)
        expect(slice_setup).to receive(:systemd_service).at_least(:once).and_return(unit_path)
        expect(slice_setup).to receive(:_run_command).with("systemctl", "show", "-p", "FragmentPath", "-p", "NeedDaemonReload", slice_name)
          .and_return("FragmentPath=\nNeedDaemonReload=no\n")
        expect(slice_setup).to receive(:_run_command).with("systemctl daemon-reload")
        slice_setup.install_systemd_unit("3-4")
      end
    end

    it "does nothing if the systemd service file already exists" do
      expect(File).to receive(:exist?).with(slice_setup.systemd_service).and_return(true)
      slice_setup.install_systemd_unit("3-4")
    end

    it "raises an error if the slice name is empty" do
      slice_setup = described_class.new("")
      expect { slice_setup.install_systemd_unit("3-4") }.to raise_error("BUG: unit name must not be empty")
    end

    it "raises an error if the slice name is system.slice" do
      slice_setup = described_class.new("system.slice")
      expect { slice_setup.install_systemd_unit("3-4") }.to raise_error("BUG: we cannot create system units")
    end

    it "raises an error if the slice name is user.slice" do
      slice_setup = described_class.new("user.slice")
      expect { slice_setup.install_systemd_unit("3-4") }.to raise_error("BUG: we cannot create system units")
    end

    it "raises an error if the slice name contains a dash" do
      slice_setup = described_class.new("slice-name.slice")
      expect { slice_setup.install_systemd_unit("3-4") }.to raise_error("BUG: unit name cannot contain a dash")
    end

    it "raises an error if allowed_cpus is nil" do
      expect { slice_setup.install_systemd_unit(nil) }.to raise_error("BUG: invalid allowed_cpus")
    end

    it "raises an error if allowed_cpus is empty" do
      expect { slice_setup.install_systemd_unit("") }.to raise_error("BUG: invalid allowed_cpus")
    end
  end

  describe "#start_systemd_unit" do
    it "starts the systemd unit and writes to the cpuset.cpus.partition file" do
      expect(slice_setup).to receive(:_run_command).with("systemctl", "start", "slice_name.slice")
      expect(File).to receive(:write).with("/sys/fs/cgroup/slice_name.slice/cpuset.cpus.partition", "member")
      slice_setup.start_systemd_unit
    end
  end

  describe "#valid_cpuset?" do
    it "can handle a valid cpuset" do
      expect(slice_setup.valid_cpuset?("0-3")).to be(true)
      expect(slice_setup.valid_cpuset?("0")).to be(true)
      expect(slice_setup.valid_cpuset?("1,2-3,5-10")).to be(true)
    end

    it "can handle an invalid cpuset" do
      expect(slice_setup.valid_cpuset?("0-3-5")).to be(false)
      expect(slice_setup.valid_cpuset?("0-")).to be(false)
      expect(slice_setup.valid_cpuset?("1,2-3,5-")).to be(false)
      expect(slice_setup.valid_cpuset?("a,b,c,d")).to be(false)
      expect(slice_setup.valid_cpuset?("-1")).to be(false)
    end

    it "returns false if the cpuset is nil or empty" do
      expect(slice_setup.valid_cpuset?(nil)).to be(false)
      expect(slice_setup.valid_cpuset?("")).to be(false)
    end
  end
end
