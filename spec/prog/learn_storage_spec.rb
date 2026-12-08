# frozen_string_literal: true

require_relative "../model/spec_helper"

RSpec.describe Prog::LearnStorage do
  describe "#transaction_around_run?" do
    it "is false" do
      expect(described_class.new(Strand.new(stack: [{}])).transaction_around_run?).to be false
    end
  end

  describe "#start" do
    it "exits, saving StorageDevice model instances" do
      vmh = Prog::Vm::HostNexus.assemble("::1").subject
      ls = described_class.new(Strand.new(stack: [{"subject_id" => vmh.id}]))
      expect(ls.sshable).to receive(:_cmd).with("df -B1 --output=source,target,size,avail").and_return(<<EOS)
Filesystem     Mounted on                   1B-blocks        Avail
/dev/sda       /                            205520896     99571712
/dev/sdb       /var/storage/devices/stor1   205520896     99571712
/dev/sdc       /var/storage/devices/stor2  3331416064   3331276800
EOS
      expect(ls.sshable).to receive(:_cmd).with("df -B1 --output=source,target,size,avail /var/storage").and_return(<<EOS)
Filesystem     Mounted on                   1B-blocks        Avail
/dev/sda       /var/storage/devices/stor1   205520896     99571712
/dev/sdb       /var/storage/devices/stor2  3331416064   3331276800
EOS
      expect(ls.sshable).to receive(:_cmd).with("ls -l /dev/disk/by-id/ | grep sda\\$ | grep 'wwn-' | sed -E 's/.*(wwn[^ ]*).*/\\1/'").and_return("wwn-some-random-id1")
      expect(ls.sshable).to receive(:_cmd).with("ls -l /dev/disk/by-id/ | grep sdb\\$ | grep 'wwn-' | sed -E 's/.*(wwn[^ ]*).*/\\1/'").and_return("wwn-some-random-id2")
      expect(ls.sshable).to receive(:_cmd).with("ls -l /dev/disk/by-id/ | grep sdc\\$ | grep 'wwn-' | sed -E 's/.*(wwn[^ ]*).*/\\1/'").and_return("wwn-some-random-id3")

      expect { ls.start }.to exit({"msg" => "created StorageDevice records"}).and change {
        StorageDevice.all.map { |d| [d.name, d.unix_device_list.sort] }.sort
      }.from([]).to([
        ["DEFAULT", ["wwn-some-random-id1"]],
        ["stor1", ["wwn-some-random-id2"]],
        ["stor2", ["wwn-some-random-id3"]],
      ])
    end

    it "exits, updating existing StorageDevice model instances" do
      vmh = Prog::Vm::HostNexus.assemble("::1").subject
      ls = described_class.new(Strand.new(stack: [{"subject_id" => vmh.id}]))
      expect(ls.sshable).to receive(:_cmd).with("df -B1 --output=source,target,size,avail").and_return(<<EOS)
Filesystem     Mounted on                   1B-blocks        Avail
/dev/nvme0n1   /                           6205520896     99571712
/dev/nvme0n2   /var/storage/devices/stor1 10737418240   7516192768
/dev/nvme0n3   /var/storage/devices/stor2  6442450944   4294967296
EOS
      expect(ls.sshable).to receive(:_cmd).with("df -B1 --output=source,target,size,avail /var/storage").and_return(<<EOS)
Filesystem     Mounted on                   1B-blocks        Avail
/dev/nvme0n2   /var/storage/devices/stor1 10737418240   7516192768
/dev/nvme0n3   /var/storage/devices/stor2  6442450944   4294967296
EOS

      allow(ls.sshable).to receive(:_cmd).with("ls -l /dev/disk/by-id/ | grep nvme0n2\\$ | grep -E 'nvme-(eui|nvme)\\.' | sed -E 's/.*(nvme-(eui|nvme)\\.[^ ]*).*/\\1/'").and_return("nvme-eui.some-random-id1")
      expect(ls.sshable).to receive(:_cmd).with("ls -l /dev/disk/by-id/ | grep nvme0n3\\$ | grep -E 'nvme-(eui|nvme)\\.' | sed -E 's/.*(nvme-(eui|nvme)\\.[^ ]*).*/\\1/'").and_return("nvme-eui.some-random-id2")

      StorageDevice.create(vm_host_id: vmh.id, name: "stor1", available_storage_gib: 100, total_storage_gib: 100, unix_device_list: ["nvme0n1"])
      expect { ls.start }.to exit({"msg" => "created StorageDevice records"}).and change {
        StorageDevice.map { |sd|
          sd.values.slice(
            :name, :available_storage_gib, :total_storage_gib,
          )
        }.sort_by { it[:name] }
      }.from(
        [{name: "stor1", total_storage_gib: 100, available_storage_gib: 100}],
      ).to(
        [
          {name: "DEFAULT", total_storage_gib: 10, available_storage_gib: 0},
          {name: "stor1", total_storage_gib: 10, available_storage_gib: 4},
          {name: "stor2", total_storage_gib: 6, available_storage_gib: 1},
        ],
      )

      expect(vmh.reload.available_storage_gib).to eq(5)
      expect(vmh.reload.total_storage_gib).to eq(26)
    end

    it "formats the storage disks before reading them when format_storage is set" do
      vmh = Prog::Vm::HostNexus.assemble("::1").subject
      ls = described_class.new(Strand.new(stack: [{"subject_id" => vmh.id, "format_storage" => true}]))
      expect(ls.sshable).to receive(:_cmd).with("sudo host/bin/format-storage-disks").ordered
      expect(ls.sshable).to receive(:_cmd).with("df -B1 --output=source,target,size,avail").ordered.and_return(<<~EOS)
        Filesystem     Mounted on                   1B-blocks        Avail
        /dev/sda       /                            205520896     99571712
      EOS
      expect(ls.sshable).to receive(:_cmd).with("df -B1 --output=source,target,size,avail /var/storage").and_return(<<~EOS)
        Filesystem     Mounted on   1B-blocks        Avail
        /dev/sda       /            205520896     99571712
      EOS
      expect(ls.sshable).to receive(:_cmd).with("ls -l /dev/disk/by-id/ | grep sda\\$ | grep 'wwn-' | sed -E 's/.*(wwn[^ ]*).*/\\1/'").and_return("wwn-some-random-id1")

      expect { ls.start }.to exit({"msg" => "created StorageDevice records"})
    end
  end

  describe Prog::LearnStorage, "#make_model_instances" do
    subject(:ls) { described_class.new(Strand.new(stack: [{"subject_id" => vmh.id}])) }

    let(:vmh) { Prog::Vm::HostNexus.assemble("::1").subject }

    it "can parse multiple file systems in /var/storage/NAME" do
      expect(ls.sshable).to receive(:_cmd).with("df -B1 --output=source,target,size,avail").and_return(<<EOS)
Filesystem     Mounted on                   1B-blocks        Avail
tmpfs          /run                        3331420160   3328692224
/dev/sda       /                         452564664320 381456842752
tmpfs          /dev/shm                   16657084416  16605118464
tmpfs          /run/lock                      5242880      5234688
tmpfs          /sys/firmware/efi/efivars       448412        74256
/dev/aaa       /boot                       2024529920   1641877504
/dev/sdb       /var/storage/devices/stor1   205520896     99571712
/dev/sdc       /var/storage/devices/stor2  3331416064   3331276800
EOS

      expect(ls.sshable).to receive(:_cmd).with("df -B1 --output=source,target,size,avail /var/storage").and_return(<<EOS)
Filesystem     Mounted on                   1B-blocks        Avail
/dev/sdb       /var/storage/devices/stor1   205520896     99571712
/dev/sdc       /var/storage/devices/stor2  3331416064   3331276800
EOS
      allow(ls.sshable).to receive(:_cmd).with("ls -l /dev/disk/by-id/ | grep sdb\\$ | grep 'wwn-' | sed -E 's/.*(wwn[^ ]*).*/\\1/'").and_return("wwn-some-random-id1")
      expect(ls.sshable).to receive(:_cmd).with("ls -l /dev/disk/by-id/ | grep sdc\\$ | grep 'wwn-' | sed -E 's/.*(wwn[^ ]*).*/\\1/'").and_return("wwn-some-random-id2")

      expect(ls.make_model_instances.map(&:name)).to eq(%w[DEFAULT stor1 stor2].freeze)
    end

    it "can use any file system that is present at '/var/storage'" do
      # First, the sshable is scanned for any file systems in
      # /var/storage/devices. Iff there are none, a second command is
      # sent to fill in the "DEFAULT" storage device.
      expect(ls.sshable).to receive(:_cmd).with("df -B1 --output=source,target,size,avail").and_return(<<EOS)
Filesystem     Mounted on                   1B-blocks        Avail
tmpfs          /run                        3331420160   3328692224
/dev/sda       /                         452564664320 381456842752
tmpfs          /dev/shm                   16657084416  16605118464
tmpfs          /run/lock                      5242880      5234688
tmpfs          /sys/firmware/efi/efivars       448412        74256
/dev/aaa       /boot                       2024529920   1641877504
EOS

      expect(ls.sshable).to receive(:_cmd).with("df -B1 --output=source,target,size,avail /var/storage").and_return(<<EOS)
Filesystem     Mounted on                   1B-blocks        Avail
/dev/sda       /                         452564664320 381456842752
EOS
      allow(ls.sshable).to receive(:_cmd).with("ls -l /dev/disk/by-id/ | grep sda\\$ | grep 'wwn-' | sed -E 's/.*(wwn[^ ]*).*/\\1/'").and_return("wwn-some-random-id1")

      sds = ls.make_model_instances
      expect(sds.map(&:name)).to eq(%w[DEFAULT].freeze)
      expect(sds.first.values.slice(:total_storage_gib, :available_storage_gib)).to eq(total_storage_gib: 421, available_storage_gib: 330)
    end

    it "can find underlying unix devices for raided disks" do
      expect(ls.sshable).to receive(:_cmd).with("df -B1 --output=source,target,size,avail").and_return(<<EOS)
Filesystem     Mounted on                   1B-blocks        Avail
tmpfs          /run                        3331420160   3328692224
/dev/sda       /                         452564664320 381456842752
tmpfs          /dev/shm                   16657084416  16605118464
tmpfs          /run/lock                      5242880      5234688
tmpfs          /sys/firmware/efi/efivars       448412        74256
/dev/aaa       /boot                       2024529920   1641877504
EOS

      expect(ls.sshable).to receive(:_cmd).with("cat /proc/mdstat").and_return(<<EOS)
Personalities : [raid1] [linear] [multipath] [raid0] [raid6] [raid5] [raid4] [raid10]
md2 : active raid1 nvme1n1p3[1] nvme0n1p3[0]
      465370432 blocks super 1.2 [2/2] [UU]
      bitmap: 3/4 pages [12KB], 65536KB chunk

md0 : active raid1 nvme1n1p1[1] nvme0n1p1[0]
      33520640 blocks super 1.2 [2/2] [UU]

md1 : active raid1 nvme1n1p2[1] nvme0n1p2[0]
      1046528 blocks super 1.2 [2/2] [UU]

unused devices: <none>
EOS

      expect(ls.sshable).to receive(:_cmd).with("df -B1 --output=source,target,size,avail /var/storage").and_return(<<EOS)
Filesystem     Mounted on                   1B-blocks        Avail
/dev/md2       /                         452564664320 381456842752
EOS

      expect(ls.sshable).to receive(:_cmd).with("ls -l /dev/disk/by-id/ | grep nvme1n1\\$ | grep -E 'nvme-(eui|nvme)\\.' | sed -E 's/.*(nvme-(eui|nvme)\\.[^ ]*).*/\\1/'").and_return("nvme-eui.random-id1")
      expect(ls.sshable).to receive(:_cmd).with("ls -l /dev/disk/by-id/ | grep nvme0n1\\$ | grep -E 'nvme-(eui|nvme)\\.' | sed -E 's/.*(nvme-(eui|nvme)\\.[^ ]*).*/\\1/'").and_return("nvme-eui.random-id2")
      expect(ls.make_model_instances.map(&:unix_device_list)).to eq([["nvme-eui.random-id1", "nvme-eui.random-id2"]])
    end

    it "can find underlying unix devices for mirrored LVM volumes" do
      expect(ls.sshable).to receive(:_cmd).with("df -B1 --output=source,target,size,avail").and_return(<<EOS)
Filesystem          Mounted on                1B-blocks        Avail
tmpfs               /run                    3331420160   3328692224
/dev/mapper/os-root /                     105089261568 102861864960
/dev/nvme7n1p1      /boot/efi               1071628288   1064919040
/dev/nvme8n1p1      /boot/efi2              1071628288   1064919040
EOS

      expect(ls.sshable).to receive(:_cmd).with("df -B1 --output=source,target,size,avail /var/storage").and_return(<<EOS)
Filesystem          Mounted on                1B-blocks        Avail
/dev/mapper/os-root /                     105089261568 102861864960
EOS

      expect(ls.sshable).to receive(:_cmd).with("lsblk -nrso NAME,TYPE /dev/mapper/os-root").and_return(<<EOS)
os-root lvm
os-root_rmeta_0 lvm
nvme7n1p2 part
nvme7n1 disk
os-root_rimage_0 lvm
nvme7n1p2 part
nvme7n1 disk
os-root_rmeta_1 lvm
nvme8n1p2 part
nvme8n1 disk
os-root_rimage_1 lvm
nvme8n1p2 part
nvme8n1 disk
EOS

      expect(ls.sshable).to receive(:_cmd).with("ls -l /dev/disk/by-id/ | grep nvme7n1\\$ | grep -E 'nvme-(eui|nvme)\\.' | sed -E 's/.*(nvme-(eui|nvme)\\.[^ ]*).*/\\1/'").and_return("nvme-eui.random-id1")
      expect(ls.sshable).to receive(:_cmd).with("ls -l /dev/disk/by-id/ | grep nvme8n1\\$ | grep -E 'nvme-(eui|nvme)\\.' | sed -E 's/.*(nvme-(eui|nvme)\\.[^ ]*).*/\\1/'").and_return("nvme-eui.random-id2")
      expect(ls.make_model_instances.map(&:unix_device_list)).to eq([["nvme-eui.random-id1", "nvme-eui.random-id2"]])
    end

    it "fails if no disks are found under a device mapper device" do
      expect(ls.sshable).to receive(:_cmd).with("lsblk -nrso NAME,TYPE /dev/mapper/os-root").and_return("os-root lvm\n")
      expect { ls.find_underlying_unix_device_names("/dev/mapper/os-root") }.to raise_error RuntimeError, "BUG: no disks found under /dev/mapper/os-root"
    end
  end
end
