# frozen_string_literal: true

class Prog::SetupLogLimits < Prog::Base
  subject_is :sshable

  label def start
    sshable.write_file("/etc/logrotate.d/00-ubicloud-maxsize", "maxsize 1G\n")
    sshable.cmd("sudo mkdir -p /etc/systemd/system/logrotate.timer.d /etc/systemd/journald.conf.d")
    sshable.write_file("/etc/systemd/system/logrotate.timer.d/hourly.conf", <<CONF)
[Timer]
OnCalendar=
OnCalendar=hourly
AccuracySec=1min
RandomizedDelaySec=5min
CONF
    sshable.write_file("/etc/systemd/journald.conf.d/size.conf", <<CONF)
[Journal]
SystemMaxUse=2G
SplitMode=none
CONF
    sshable.cmd("sudo systemctl daemon-reload")
    sshable.cmd("sudo systemctl restart logrotate.timer")
    sshable.cmd("sudo systemctl restart systemd-journald")
    sshable.cmd("sudo find /var/log/journal -name 'user-*.journal' -delete")
    pop "log limits configured"
  end
end
