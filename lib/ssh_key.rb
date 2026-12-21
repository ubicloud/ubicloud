# frozen_string_literal: true

require "base64"
require "openssl"
require "stringio"

require "ed25519"
require_relative "net_ssh"

class SshKey
  def self.generate
    new OpenSSL::PKey::EC.generate("secp384r1")
  end

  # An Ed25519 keypair is 64 raw bytes. An EC key is stored as DER with
  # its public key, which is longer.
  def self.from_binary(keypair)
    if keypair.bytesize == 64
      new Ed25519::SigningKey.from_keypair keypair
    else
      new OpenSSL::PKey::EC.new(keypair)
    end
  end

  def initialize(signer)
    @signer = signer
  end

  def keypair
    @signer.is_a?(OpenSSL::PKey::EC) ? @signer.to_der : @signer.keypair
  end

  def private_key
    return @private_key if @private_key
    # net-ssh and OpenSSH read EC keys in PEM format.
    return @private_key = @signer.to_pem if @signer.is_a?(OpenSSL::PKey::EC)

    # N.B. net-ssh only supports one private key in a key_data at one
    # time, in ed25519.rb in 7.1.0:
    #
    #    raise ArgumentError.new("Only 1 key is supported in ssh keys #{num_keys} was in private key") unless num_keys == 1
    #
    # Kudos
    # https://dnaeon.github.io/openssh-private-key-binary-format/ with
    # excerpts and replication of primary references below.
    #
    # https://cvsweb.openbsd.org/src/usr.bin/ssh/PROTOCOL.key?annotate=HEAD
    #
    # byte[]  AUTH_MAGIC
    # string  ciphername
    # string  kdfname
    # string  kdfoptions
    # uint32  number of keys N
    # string  publickey1
    # string  publickey2
    # ...
    # string  publickeyN
    # string  encrypted, padded list of private keys
    #
    # We don't use OpenSSH encryption, preferring column encryption or
    # some other application method, so he encipherment will be none:
    #
    # > For unencrypted keys the cipher "none" and the KDF "none" are
    # > used with empty passphrases. The options if the KDF "none" are
    # > the empty string.
    #
    # uint32  checkint
    # uint32  checkint
    # byte[]  privatekey1
    # string  comment1
    # byte[]  privatekey2
    # string  comment2
    # ...
    # string  privatekeyN
    # string  commentN
    # byte    1
    # byte    2
    # byte    3
    # ...
    # byte    padlen % 255
    #
    # > The list of privatekey/comment pairs is padded with the bytes
    # > 1, 2, 3, ... until the total length is a multiple of the
    # > cipher block size.
    #
    # If here is no cipher, the padding is eight:
    # https://github.com/openssh/openssh-portable/blob/eba523f0a130f1cce829e6aecdcefa841f526a1a/cipher.c#L86
    #
    # The byte array containing he private key has a per-key defined
    # level of protocol.
    checkint = rand(0..(2**32 - 1))
    verify_key_bytes = @signer.verify_key.to_bytes
    nested_private_key = Net::SSH::Buffer.from(
      :long, checkint,
      :long, checkint,
      # 'encrypted' private keys
      :string, "ssh-ed25519",
      :string, verify_key_bytes,
      :string, @signer.keypair,
      :string, "", # empty "comment" field
    )

    # Negative modulus is a handy trick to fill out pads like this.
    padding = (nested_private_key.length % -8).abs
    nested_private_key.write("\x01\x02\x03\x04\x05\x06\x07\x08".slice(0, padding))
    # simplecov:disable
    fail "BUG: padding broken" unless nested_private_key.length % 8 == 0
    # simplecov:enable

    @private_key = StringIO.open { |s|
      s.puts "-----BEGIN OPENSSH PRIVATE KEY-----"
      s.write Base64.encode64(Net::SSH::Buffer.from(
        :raw, "openssh-key-v1\0", # AUTH_MAGIC
        :string, "none", # cipher
        :string, "none", # kdf
        :string, "", # kdfoptions
        :long, 1, # number of keys N
        :string, Net::SSH::Buffer.from(
          :string, "ssh-ed25519",
          :string, verify_key_bytes,
        ).content, # publickey1
        :string, nested_private_key.content, # privatekey1
      ).content)
      s.puts "-----END OPENSSH PRIVATE KEY-----"
      s.string
    }
  end

  def public_key
    @public_key ||= if @signer.is_a?(OpenSSL::PKey::EC)
      "#{@signer.ssh_type} #{Base64.strict_encode64(@signer.to_blob)}"
    else
      "ssh-ed25519 " + Base64.strict_encode64(Net::SSH::Buffer.from(
        :string, "ssh-ed25519",
        :string, @signer.verify_key.to_bytes,
      ).content)
    end
  end
end
