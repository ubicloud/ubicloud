# frozen_string_literal: true

require_relative "../lib/sshd_config_setup"
require "tmpdir"
require "fileutils"

RSpec.describe SshdConfigSetup do
  subject(:setup) { described_class.new }

  let(:dir) { Dir.mktmpdir }
  let(:path) { File.join(dir, "10-clover.conf") }

  let(:config_with_mlkem) do
    <<~CONFIG
      # Supported HostKey algorithms by order of preference.
      HostKey /etc/ssh/ssh_host_ed25519_key
      HostKey /etc/ssh/ssh_host_ecdsa384_key
      HostKey /etc/ssh/ssh_host_rsa_key
      HostKey /etc/ssh/ssh_host_ecdsa_key

      KexAlgorithms mlkem768x25519-sha256,sntrup761x25519-sha512@openssh.com,ecdh-sha2-nistp521

      Ciphers chacha20-poly1305@openssh.com,aes256-ctr,aes128-gcm@openssh.com

      MACs hmac-sha2-512-etm@openssh.com

      # Password based logins are disabled - only public key based logins are allowed.
      AuthenticationMethods publickey

      # LogLevel VERBOSE logs user's key fingerprint on login. Needed to have a clear audit track of which key was using to log in.
      LogLevel VERBOSE

      # Terminate sessions with clients that cannot return packets rapidly.
      ClientAliveInterval 2
      ClientAliveCountMax 20

      # Increase the maximum number of concurrent unauthenticated connections.
      MaxStartups 50:1:150

      # Reduce the time allowed for login.
      LoginGraceTime 20s
    CONFIG
  end

  let(:config_without_mlkem) do
    <<~CONFIG
      # Supported HostKey algorithms by order of preference.
      HostKey /etc/ssh/ssh_host_ed25519_key
      HostKey /etc/ssh/ssh_host_ecdsa384_key
      HostKey /etc/ssh/ssh_host_rsa_key
      HostKey /etc/ssh/ssh_host_ecdsa_key

      KexAlgorithms sntrup761x25519-sha512@openssh.com,ecdh-sha2-nistp521

      Ciphers chacha20-poly1305@openssh.com,aes256-ctr,aes128-gcm@openssh.com

      MACs hmac-sha2-512-etm@openssh.com

      # Password based logins are disabled - only public key based logins are allowed.
      AuthenticationMethods publickey

      # LogLevel VERBOSE logs user's key fingerprint on login. Needed to have a clear audit track of which key was using to log in.
      LogLevel VERBOSE

      # Terminate sessions with clients that cannot return packets rapidly.
      ClientAliveInterval 2
      ClientAliveCountMax 20

      # Increase the maximum number of concurrent unauthenticated connections.
      MaxStartups 50:1:150

      # Reduce the time allowed for login.
      LoginGraceTime 20s
    CONFIG
  end

  before do
    stub_const("SshdConfigSetup::CONFIG_PATH", path)
  end

  after do
    FileUtils.remove_entry(dir)
  end

  describe "#config" do
    it "adds ML-KEM when ssh -Q kex lists it" do
      expect(setup).to receive(:_run_command).with("ssh", "-Q", "kex").and_return(<<~KEX)
        curve25519-sha256
        mlkem768x25519-sha256
        sntrup761x25519-sha512@openssh.com
      KEX

      expect(setup.config).to eq(config_with_mlkem)
    end

    it "does not add ML-KEM when ssh -Q kex omits it" do
      expect(setup).to receive(:_run_command).with("ssh", "-Q", "kex").and_return(<<~KEX)
        curve25519-sha256
        sntrup761x25519-sha512@openssh.com
      KEX

      expect(setup.config).to eq(config_without_mlkem)
    end

    it "matches the ML-KEM name exactly" do
      expect(setup).to receive(:_run_command).with("ssh", "-Q", "kex").and_return(<<~KEX)
        mlkem768x25519-sha256@example
        curve25519-sha256
        sntrup761x25519-sha512@openssh.com
      KEX

      expect(setup.config).to eq(config_without_mlkem)
    end
  end

  describe "P384_HOST_KEY" do
    it "is a HostKey of the config" do
      expect(setup).to receive(:_run_command).with("ssh", "-Q", "kex").and_return("")
      expect(setup.config).to include("HostKey #{described_class::P384_HOST_KEY}\n")
    end
  end

  describe "KEX_ALGORITHMS" do
    it "offers only the algorithms the clients use" do
      expect(described_class::KEX_ALGORITHMS).to eq(["sntrup761x25519-sha512@openssh.com", "ecdh-sha2-nistp521"])
    end
  end

  describe "#run" do
    let(:host_key) { File.join(dir, "ssh_host_ecdsa384_key") }

    before do
      stub_const("SshdConfigSetup::P384_HOST_KEY", host_key)
      File.write(host_key, "key")
    end

    {"missing" => ->(key) { File.delete(key) }, "empty" => ->(key) { File.write(key, "") }}.each do |state, prepare|
      it "makes the P-384 host key when it is #{state}" do
        prepare.call(host_key)
        expect(setup).to receive(:_run_command).with("ssh-keygen", "-q", "-t", "ecdsa", "-b", "384", "-N", "", "-f", host_key).ordered do
          expect(File.exist?(host_key)).to be false
        end
        expect(setup).to receive(:_run_command).with("ssh", "-Q", "kex").ordered.and_return("")
        expect(setup).to receive(:_run_command).with("/usr/sbin/sshd", "-t", "-f", "#{path}.tmp").ordered
        expect(setup).to receive(:_run_command).with("/usr/sbin/sshd", "-t").ordered
        expect(setup).to receive(:_run_command).with("systemctl", "reload", "ssh").ordered

        setup.run

        expect(File.read(path)).to eq(config_without_mlkem)
      end
    end

    it "publishes and validates a config when none exists" do
      temp_content = nil
      published_while_validating = nil
      expect(setup).to receive(:_run_command).with("ssh", "-Q", "kex").ordered.and_return("mlkem768x25519-sha256\n")
      expect(setup).to receive(:_run_command).with("/usr/sbin/sshd", "-t", "-f", "#{path}.tmp").ordered do
        temp_content = File.read("#{path}.tmp")
        published_while_validating = File.exist?(path)
      end
      expect(setup).to receive(:_run_command).with("/usr/sbin/sshd", "-t").ordered
      expect(setup).to receive(:_run_command).with("systemctl", "reload", "ssh").ordered

      setup.run

      expect(temp_content).to eq(config_with_mlkem)
      expect(published_while_validating).to be(false)
      expect(File.read(path)).to eq(config_with_mlkem)
      expect(File.stat(path).mode & 0o777).to eq(0o644)
    end

    it "replaces an existing config" do
      File.write(path, "old\n")
      expect(setup).to receive(:_run_command).with("ssh", "-Q", "kex").ordered.and_return("")
      expect(setup).to receive(:_run_command).with("/usr/sbin/sshd", "-t", "-f", "#{path}.tmp").ordered
      expect(setup).to receive(:_run_command).with("/usr/sbin/sshd", "-t").ordered
      expect(setup).to receive(:_run_command).with("systemctl", "reload", "ssh").ordered

      setup.run

      expect(File.read(path)).to eq(config_without_mlkem)
      expect(File.stat(path).mode & 0o777).to eq(0o644)
    end

    it "never publishes a candidate sshd rejects" do
      File.write(path, "old\n")
      expect(setup).to receive(:_run_command).with("ssh", "-Q", "kex").ordered.and_return("")
      expect(setup).to receive(:_run_command).with("/usr/sbin/sshd", "-t", "-f", "#{path}.tmp").ordered.and_raise(CommandFail.new("command failed", "", "Bad SSH2 KexAlgorithms"))
      expect(setup).not_to receive(:_run_command).with("systemctl", "reload", "ssh")

      expect { setup.run }.to raise_error(CommandFail)
      expect(File.read(path)).to eq("old\n")
    end

    it "restores the previous config when the whole config fails validation" do
      File.write(path, "old\n")
      expect(setup).to receive(:_run_command).with("ssh", "-Q", "kex").ordered.and_return("")
      expect(setup).to receive(:_run_command).with("/usr/sbin/sshd", "-t", "-f", "#{path}.tmp").ordered
      expect(setup).to receive(:_run_command).with("/usr/sbin/sshd", "-t").ordered.and_raise(CommandFail.new("command failed", "", "bad config"))
      expect(setup).not_to receive(:_run_command).with("systemctl", "reload", "ssh")

      expect { setup.run }.to raise_error(CommandFail)
      expect(File.read(path)).to eq("old\n")
    end

    it "removes a newly published config when the whole config fails validation" do
      expect(setup).to receive(:_run_command).with("ssh", "-Q", "kex").ordered.and_return("")
      expect(setup).to receive(:_run_command).with("/usr/sbin/sshd", "-t", "-f", "#{path}.tmp").ordered
      expect(setup).to receive(:_run_command).with("/usr/sbin/sshd", "-t").ordered.and_raise(CommandFail.new("command failed", "", "bad config"))
      expect(setup).not_to receive(:_run_command).with("systemctl", "reload", "ssh")

      expect { setup.run }.to raise_error(CommandFail)
      expect(File.exist?(path)).to be(false)
    end
  end
end
