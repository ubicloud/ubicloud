# frozen_string_literal: true

require_relative "../../common/lib/util"
require "openssl"
require "base64"
require "securerandom"

class StorageKeyEncryption
  def initialize(key_encryption_cipher)
    @key_encryption_cipher = key_encryption_cipher
  end

  # Wrap a plaintext with AES-256-GCM:
  # [12-byte nonce || ciphertext || 16-byte tag]
  def self.aes256gcm_encrypt(key, auth_data, plaintext)
    cipher = OpenSSL::Cipher.new("aes-256-gcm")
    cipher.encrypt
    cipher.key = key
    nonce = SecureRandom.random_bytes(12)
    cipher.iv = nonce
    cipher.auth_data = auth_data
    nonce << cipher.update(plaintext) << cipher.final << cipher.auth_tag
  end

  # Inverse of aes256gcm_encrypt.
  def self.aes256gcm_decrypt(key, auth_data, wrapped)
    cipher = OpenSSL::Cipher.new("aes-256-gcm")
    cipher.decrypt
    cipher.key = key
    cipher.iv = wrapped[0, 12]
    cipher.auth_data = auth_data
    cipher.auth_tag = wrapped[-16..]
    cipher.update(wrapped[12...-16]) + cipher.final
  end

  def wrap_key(key)
    algorithm = @key_encryption_cipher["algorithm"]
    fail "currently only aes-256-gcm is supported" unless algorithm == "aes-256-gcm"

    cipher = OpenSSL::Cipher.new(algorithm)
    cipher.encrypt
    cipher.key = Base64.decode64(@key_encryption_cipher["key"])
    cipher.iv = Base64.decode64(@key_encryption_cipher["init_vector"])
    cipher.auth_data = @key_encryption_cipher["auth_data"]
    [
      cipher.update(key) + cipher.final,
      cipher.auth_tag,
    ]
  end

  def unwrap_key(encrypted_key)
    algorithm = @key_encryption_cipher["algorithm"]
    fail "currently only aes-256-gcm is supported" unless algorithm == "aes-256-gcm"

    decipher = OpenSSL::Cipher.new(algorithm)
    decipher.decrypt
    decipher.key = Base64.decode64(@key_encryption_cipher["key"])
    decipher.iv = Base64.decode64(@key_encryption_cipher["init_vector"])
    decipher.auth_data = @key_encryption_cipher["auth_data"]

    auth_tag = encrypted_key[1]

    # We reject if auth_tag length is not the spec maximum (16), see
    # https://github.com/ruby/openssl/issues/63 for more details.
    fail "Invalid auth_tag size: #{auth_tag.bytesize}" unless auth_tag.bytesize == 16

    decipher.auth_tag = auth_tag
    decipher.update(encrypted_key[0]) + decipher.final
  end

  def wrap_key_b64(key_hex)
    Base64.strict_encode64(wrap_key([key_hex].pack("H*")).join)
  end

  def unwrap_key_b64(wrapped_b64)
    blob = Base64.decode64(wrapped_b64)
    unwrap_key([blob[0...-16], blob[-16..]]).unpack1("H*")
  end
end
