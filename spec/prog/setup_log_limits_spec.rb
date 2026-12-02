# frozen_string_literal: true

require_relative "../model/spec_helper"

RSpec.describe Prog::SetupLogLimits do
  subject(:sl) {
    described_class.new(Strand.create_with_id(sshable, prog: "SetupLogLimits", label: "start"))
  }

  let(:sshable) { Sshable.create }

  describe "#start" do
    it "caps rotated logs at 1 GiB, rotates hourly, caps the journal at 2 GiB in one file, and pops" do
      expect(sl.sshable).to receive(:_cmd).with("sudo tee /etc/logrotate.d/00-ubicloud-maxsize > /dev/null", stdin: "maxsize 1G\n")
      expect(sl.sshable).to receive(:_cmd).with("sudo mkdir -p /etc/systemd/system/logrotate.timer.d /etc/systemd/journald.conf.d")
      expect(sl.sshable).to receive(:_cmd).with("sudo tee /etc/systemd/system/logrotate.timer.d/hourly.conf > /dev/null", stdin: "[Timer]\nOnCalendar=\nOnCalendar=hourly\nAccuracySec=1min\nRandomizedDelaySec=5min\n")
      expect(sl.sshable).to receive(:_cmd).with("sudo tee /etc/systemd/journald.conf.d/size.conf > /dev/null", stdin: "[Journal]\nSystemMaxUse=2G\nSplitMode=none\n")
      expect(sl.sshable).to receive(:_cmd).with("sudo systemctl daemon-reload")
      expect(sl.sshable).to receive(:_cmd).with("sudo systemctl restart logrotate.timer")
      expect(sl.sshable).to receive(:_cmd).with("sudo systemctl restart systemd-journald")
      expect(sl.sshable).to receive(:_cmd).with("sudo find /var/log/journal -name 'user-*.journal' -delete")
      expect { sl.start }.to exit({"msg" => "log limits configured"})
    end
  end
end
