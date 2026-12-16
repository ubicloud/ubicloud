# frozen_string_literal: true

require "open3"
require "tmpdir"

RSpec.describe SshKey do
  {
    "ssh-ed25519" => [-> { described_class.generate }, "ED25519"],
    "ecdsa-sha2-nistp384" => [-> { described_class.new(OpenSSL::PKey::EC.generate("secp384r1")) }, "ECDSA"],
  }.each do |type, (make, openssh_name)|
    it "can make a #{type} key that loads successfully" do
      # Catenate a few simple tests together for speedup.
      sk = instance_exec(&make)
      expect(sk.public_key).to start_with "#{type} "

      # Test round trip.
      sk2 = described_class.from_binary(sk.keypair)
      expect(sk2.keypair).to eq sk.keypair
      expect(sk2.public_key).to eq sk.public_key

      # Test parsing.
      parsed = Net::SSH::KeyFactory.load_data_private_key(sk.private_key)
      expect("#{parsed.ssh_type} #{Base64.strict_encode64(parsed.to_blob)}").to eq sk.public_key
      signature = parsed.ssh_do_sign("data")
      expect(Net::SSH::Buffer.new(Base64.decode64(sk.public_key.split[1])).read_key.ssh_do_verify(signature, "data")).to be true

      # Test caching.
      expect(sk.private_key).to equal sk.private_key
      expect(sk.public_key).to equal sk.public_key
    end

    it "makes #{type} private keys that are compatible with openssh" do
      ssh_key = instance_exec(&make)
      Dir.mktmpdir do |d|
        File.write("#{d}/key", ssh_key.private_key, perm: 0o600)
        File.write("#{d}/key.pub", ssh_key.public_key)
        test_data = "test\n"
        File.write("#{d}/data", test_data)

        # Sign the data
        stdout, stderr, status = Open3.capture3("ssh-keygen -Y sign -f #{d}/key -n test@ubicloud.com #{d}/data")
        expect(status).to(
          be_success,
          "Expected ssh-keygen sign to succeed, but it failed.\nStatus: #{status}\nSTDOUT: #{stdout}\nSTDERR: #{stderr}",
        )

        File.write("#{d}/signers", "test #{ssh_key.public_key}")

        # Verify the signature
        stdout, stderr, status = Open3.capture3(
          "ssh-keygen -Y verify -f #{d}/signers -I test -n test@ubicloud.com -s #{d}/data.sig",
          stdin_data: test_data,
        )
        expect(stderr).to be_empty
        expect(stdout).to match(/\AGood "test@ubicloud.com" signature for test with #{openssh_name} key .*\n\z/)
        expect(status).to be_success
      end
    end
  end
end
