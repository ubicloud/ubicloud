# frozen_string_literal: true

require "fileutils"
require "open3"
require "tmpdir"
require_relative "../model/spec_helper"

RSpec.describe Prog::RotateSshKey do
  subject(:rsk) { described_class.new(st) }

  let(:old_key) { SshKey.new(Ed25519::SigningKey.generate) }
  let(:new_key) { SshKey.generate }
  let(:host_key) { SshKey.new(Ed25519::SigningKey.generate) }

  let(:sshable) {
    Sshable.create(
      host: "test.localhost",
      unix_user: "ubi",
      raw_private_key_1: old_key.keypair,
      host_keys: [host_key.public_key],
    )
  }

  let(:st) {
    Strand.create_with_id(sshable, prog: "RotateSshKey", label: "start")
  }

  def expect_login(*keys)
    expect(Net::SSH).to receive(:start).with(
      "test.localhost",
      "ubi",
      hash_including(key_data: keys.map(&:private_key), verify_host_key: :always, known_hosts: Sshable::KnownHosts),
    )
  end

  describe "#transaction_around_run?" do
    it "is false" do
      expect(rsk.transaction_around_run?).to be false
    end
  end

  describe "#start" do
    it "generates a new P-384 key and naps before rotating" do
      expect { rsk.start }.to hop("rotate", nap: Strand::LEASE_EXPIRATION)
      expect(sshable.reload.keys.map { it.public_key.split.first }).to eq %w[ssh-ed25519 ecdsa-sha2-nistp384]
      expect(rsk.deadline_message).to eq "rotate the login key of #{sshable.ubid}"
    end

    it "keeps an existing pending key" do
      existing_key = SshKey.generate
      sshable.update(raw_private_key_2: existing_key.keypair)

      expect { rsk.start }.to hop("rotate", nap: Strand::LEASE_EXPIRATION)
      expect(sshable.reload.raw_private_key_2).to eq existing_key.keypair
    end
  end

  describe "#before_run" do
    it "pops when the sshable is gone" do
      sshable.destroy

      expect { rsk.before_run }.to exit({"msg" => "sshable is gone"})
    end

    it "exits when the destroy semaphore is set" do
      Semaphore.incr(st.id, "destroy")

      expect { rsk.before_run }.to exit({"msg" => "exiting early due to destroy semaphore"})
    end
  end

  describe "#rotate" do
    let(:install_cmd) {
      <<~SH
        set -ueo pipefail
        grep -qxF #{new_key.public_key.shellescape} ~/.ssh/authorized_keys || printf '\\n%s\\n' #{new_key.public_key.shellescape} >> ~/.ssh/authorized_keys
      SH
    }

    let(:retire_cmd) {
      swap_key = "s|#{old_key.public_key}|#{new_key.public_key}|"
      <<~SH
        set -ueo pipefail
        sudo true
        tmp=$(mktemp ~/.ssh/authorized_keys.XXXXXX)
        trap 'rm -f "$tmp"' EXIT
        grep -avF #{old_key.public_key.shellescape} ~/.ssh/authorized_keys > "$tmp"
        grep -qxF #{new_key.public_key.shellescape} "$tmp"
        sync "$tmp"
        mv "$tmp" ~/.ssh/authorized_keys
        rm -f ~/.ssh/authorized_keys2
        sync ~/.ssh
        if sudo test -e /home/rhizome/.ssh/authorized_keys; then
          rhizome_tmp=/home/rhizome/.ssh/authorized_keys.$$
          sudo install -o rhizome -g rhizome -m 0600 /dev/null "$rhizome_tmp"
          echo #{new_key.public_key.shellescape} | sudo tee "$rhizome_tmp" > /dev/null
          sudo sync "$rhizome_tmp"
          sudo mv "$rhizome_tmp" /home/rhizome/.ssh/authorized_keys
          sudo sync /home/rhizome/.ssh
        fi
        if sudo test -e /root/.ssh/authorized_keys; then
          sudo sed -i #{swap_key.shellescape} /root/.ssh/authorized_keys
        fi
      SH
    }

    it "pops when no rotation is in progress" do
      expect(rsk.sshable).not_to receive(:_cmd)
      expect(Net::SSH).not_to receive(:start)
      expect { rsk.rotate }.to exit({"msg" => "no login key rotation in progress"})
    end

    context "with a new key installed in the database" do
      let(:sess) { Net::SSH::Connection::Session.allocate }

      before do
        sshable.update(raw_private_key_2: new_key.keypair)
      end

      it "installs the new key, retires the old key, and promotes the new key in the database" do
        create_vm(id: sshable.id, public_key: old_key.public_key)
        expect(rsk.sshable).to receive(:_cmd).with(install_cmd).ordered
        expect_login(new_key).and_yield(sess).ordered
        expect(rsk.sshable).to receive(:_cmd).with(retire_cmd, session: sess).ordered
        expect { rsk.rotate }.to hop("test_rotation")
        expect(sshable.reload.keys.map(&:public_key)).to eq [new_key.public_key]
        expect(Vm[sshable.id].public_key).to eq new_key.public_key
      end

      it "keeps both keys when the new key is rejected" do
        expect(rsk.sshable).to receive(:_cmd).with(install_cmd)
        expect_login(new_key).and_raise(Net::SSH::AuthenticationFailed.new("ubi"))
        expect { rsk.rotate }.to raise_error(Net::SSH::AuthenticationFailed)
        expect(sshable.reload.keys.map(&:public_key)).to eq [old_key.public_key, new_key.public_key]
      end

      it "keeps both keys when retiring the old key fails" do
        expect(rsk.sshable).to receive(:_cmd).with(install_cmd)
        expect_login(new_key).and_yield(sess)
        expect(rsk.sshable).to receive(:_cmd).with(retire_cmd, session: sess).and_raise(Sshable::SshError.new(retire_cmd, "", "", 1, nil))
        expect { rsk.rotate }.to raise_error(Sshable::SshError)
        expect(sshable.reload.keys.map(&:public_key)).to eq [old_key.public_key, new_key.public_key]
      end

      it "fails if the stored keys change while it runs" do
        other_key = SshKey.generate
        other_ciphertext = Sshable.create(host: "other.localhost", raw_private_key_2: other_key.keypair).values[:raw_private_key_2]
        expect(rsk.sshable).to receive(:_cmd).with(install_cmd)
        expect_login(new_key).and_yield(sess)
        expect(rsk.sshable).to receive(:_cmd).with(retire_cmd, session: sess) do
          rsk.allow_database_modifications!
          sshable.this.update(raw_private_key_2: other_ciphertext)
        end
        expect { catch(:prog_return) { rsk.rotate }.call }.to raise_error(RuntimeError, "Unexpected number of changed records: 0")
        expect(sshable.reload.keys.map(&:public_key)).to eq [old_key.public_key, other_key.public_key]
      end

      it "fails if another rotation promotes while it runs" do
        expect(rsk.sshable).to receive(:_cmd).with(install_cmd) do
          rsk.allow_database_modifications!
          sshable.this.update(raw_private_key_1: Sequel[:raw_private_key_2], raw_private_key_2: nil)
          rsk.sshable.reload
        end
        expect_login(new_key).and_yield(sess)
        expect(rsk.sshable).to receive(:_cmd).with(retire_cmd, session: sess)
        expect { catch(:prog_return) { rsk.rotate }.call }.to raise_error(RuntimeError, "Unexpected number of changed records: 0")
        expect(sshable.reload.keys.map(&:public_key)).to eq [new_key.public_key]
      end

      context "when the scripts run for real" do
        let(:home) { Dir.mktmpdir }
        let(:login_path) { File.join(home, ".ssh", "authorized_keys") }
        let(:rhizome_path) { File.join(home, "rhizome", ".ssh", "authorized_keys") }
        let(:root_path) { File.join(home, "root", ".ssh", "authorized_keys") }
        let(:other_key_line) { "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOtherKey other\xE9".b }
        let(:operator_key) { "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOperator operator@ubicloud" }
        let(:env) {
          {
            "HOME" => home,
            "PATH" => "#{File.join(home, "bin")}:#{ENV["PATH"]}",
            "LC_ALL" => "C.UTF-8",
          }
        }
        let(:mapping_sudo) {
          <<~SH
            #!/bin/bash
            set -euo pipefail
            args=()
            while (($# > 0)); do
              case "$1" in
                -o|-g) shift 2 ;;
                /home/rhizome/*) args+=("$HOME/rhizome/${1#/home/rhizome/}"); shift ;;
                /root/*) args+=("$HOME/root/${1#/root/}"); shift ;;
                *) args+=("$1"); shift ;;
              esac
            done
            exec "${args[@]}"
          SH
        }

        before do
          FileUtils.mkdir_p([File.join(home, ".ssh"), File.join(home, "bin"), File.join(home, "rhizome", ".ssh"), File.join(home, "root", ".ssh")])
          File.write(File.join(home, "bin", "sudo"), mapping_sudo, perm: 0o755)
          File.binwrite(login_path, "#{other_key_line}\n#{old_key.public_key}".b)
          File.write(File.join(home, ".ssh", "authorized_keys2"), "ssh-ed25519 stale\n")
          File.write(rhizome_path, "#{old_key.public_key}\n")
          File.write(root_path, "#{old_key.public_key}\n#{operator_key}\n")
          expect(rsk.sshable).to receive(:_cmd).twice do |cmd, **|
            out, status = Open3.capture2e(env, "bash", "-c", cmd)
            raise Sshable::SshError.new(cmd, out, "", status.exitstatus, nil) unless status.success?
            out
          end
        end

        after { FileUtils.rm_rf(home) }

        it "replaces the old key everywhere and keeps other keys" do
          expect_login(new_key).and_yield(sess)
          expect { rsk.rotate }.to hop("test_rotation")

          login = File.binread(login_path)
          expect(login).to eq "#{other_key_line}\n#{new_key.public_key}\n".b
          expect(login).not_to include(old_key.public_key)
          expect(File.read(rhizome_path)).to eq "#{new_key.public_key}\n"
          expect(File.read(root_path)).to eq "#{new_key.public_key}\n#{operator_key}\n"
          expect(File.stat(login_path).mode & 0o777).to eq 0o600
          expect(File.stat(rhizome_path).mode & 0o777).to eq 0o600
          expect(File.exist?(File.join(home, ".ssh", "authorized_keys2"))).to be false
          expect(Dir.glob(File.join(home, ".ssh", "authorized_keys.*"))).to be_empty
          expect(Dir.glob(File.join(home, "rhizome", ".ssh", "authorized_keys.*"))).to be_empty
        end

        it "changes nothing when sudo does not work" do
          File.write(File.join(home, "bin", "sudo"), "#!/bin/bash\nexit 1\n", perm: 0o755)
          expect_login(new_key).and_yield(sess)
          expect { rsk.rotate }.to raise_error(Sshable::SshError)

          login = File.binread(login_path)
          expect(login).to include(old_key.public_key)
          expect(login).to include(new_key.public_key)
          expect(File.read(rhizome_path)).to eq "#{old_key.public_key}\n"
          expect(File.read(root_path)).to eq "#{old_key.public_key}\n#{operator_key}\n"
          expect(sshable.reload.keys.map(&:public_key)).to eq [old_key.public_key, new_key.public_key]
        end
      end
    end
  end

  describe "#test_rotation" do
    let(:sess) { Net::SSH::Connection::Session.allocate }

    before do
      sshable.update(raw_private_key_1: new_key.keypair)
      expect_login(*sshable.keys).and_yield(sess)
    end

    it "can connect with the current keys" do
      expect(rsk.sshable).to receive(:_cmd).with("true", session: sess)
      expect { rsk.test_rotation }.to exit({"msg" => "key rotated successfully"})
    end
  end
end
