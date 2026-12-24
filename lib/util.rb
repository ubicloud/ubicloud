# frozen_string_literal: true

require_relative "net_ssh"
require "openssl"
require "erubi"
require "tilt"
require "fileutils"

module Util
  # A minimal, non-cached SSH implementation.
  #
  # It must log into an account that can escalate to root via "sudo,"
  # which typically includes the "root" account reflexively.  The
  # ssh-agent is employed by default here, since personnel are thought
  # to be involved with preparing new VmHosts.
  def self.rootish_ssh(host, user, keys, cmd, passphrase: nil, **)
    Net::SSH.start(host, user,
      Sshable::COMMON_SSH_ARGS.merge(key_data: keys, passphrase:,
        use_agent: Config.development?)) do |ssh|
      ret = ssh.exec!(cmd, **)
      fail "Ssh command failed: #{ret}" unless ret.exitstatus.zero?

      ret
    end
  end

  def self.parse_key(key_data)
    OpenSSL::PKey::EC.new(key_data)
  rescue OpenSSL::PKey::PKeyError
    OpenSSL::PKey::RSA.new(key_data)
  end

  def self.create_root_certificate(common_name:, duration:)
    create_certificate(
      subject: "/C=US/O=Ubicloud/CN=#{common_name}",
      extensions: ["basicConstraints=critical,CA:TRUE", "keyUsage=cRLSign,keyCertSign", "subjectKeyIdentifier=hash"],
      duration:,
    ).map(&:to_pem)
  end

  def self.cert_expires_at(cert)
    cert = OpenSSL::X509::Certificate.new(cert)
  rescue
    nil
  else
    cert.not_after
  end

  def self.create_certificate(subject:, duration:, extensions: [], issuer_cert: nil, issuer_key: nil)
    cert = OpenSSL::X509::Certificate.new
    key = OpenSSL::PKey::EC.generate("secp384r1")

    # If the issuer is nil, we will create a self-signed certificate.
    if issuer_cert.nil?
      issuer_cert = cert
      issuer_key = key
    else
      # Distinguish roots with matching names during rotation.
      extensions += ["authorityKeyIdentifier=keyid:always"]
    end

    # Set certificate details
    cert.version = 2 # X.509v3
    cert.serial = OpenSSL::BN.rand(128, 0)
    cert.subject = OpenSSL::X509::Name.parse(subject)
    cert.issuer = issuer_cert.subject
    cert.not_before = Time.now
    cert.not_after = Time.now + duration
    cert.public_key = key

    # Add extensions
    ef = OpenSSL::X509::ExtensionFactory.new
    ef.subject_certificate = cert
    ef.issuer_certificate = issuer_cert
    extensions.each do |extension|
      cert.add_extension(ef.create_extension(extension))
    end

    # Sign
    cert.sign(issuer_key, OpenSSL::Digest.new("SHA256"))

    [cert, key]
  end

  # Keeps subject, issuer, key, not_before and extensions, so certificates the
  # original issued verify against it.
  def self.reissue_certificate(cert, key, not_after:)
    cert = OpenSSL::X509::Certificate.new(cert)
    cert.serial = OpenSSL::BN.rand(128, 0)
    cert.not_after = not_after
    cert.sign(OpenSSL::PKey::EC.new(key), OpenSSL::Digest.new("SHA256"))
    cert.to_pem
  end

  # Retain only the tail of very long stderr when serializing exceptions.
  STDERR_LOG_TAIL = 2000

  def self.exception_to_hash(ex, backtrace: ex.backtrace[0...50], into: {})
    exception = into[:exception] = {message: ex.message, class: ex.class.to_s, backtrace:}
    if ex.respond_to?(:stderr) && !(stderr = ex.stderr).to_s.empty?
      exception[:stderr] = (stderr.bytesize > STDERR_LOG_TAIL) ? "...#{stderr.byteslice(-STDERR_LOG_TAIL..)}" : stderr
    end
    # Don't log causes if we aren't logging backtraces
    if backtrace && (cause = ex.cause)
      array = into[:causes] = []
      while cause && (cause != ex)
        ex = cause
        cause = ex.cause
        array << {message: ex.message, class: ex.class.to_s, backtrace: ex.backtrace[0...3]}
      end
    end
    into
  end

  def self.safe_write_to_file(filename, content)
    FileUtils.mkdir_p(File.dirname(filename))
    temp_filename = filename + ".tmp"
    File.open("#{temp_filename}.lock", File::RDWR | File::CREAT) do |lock_file|
      lock_file.flock(File::LOCK_EX)
      File.write(temp_filename, content)
      File.rename(temp_filename, filename)
    end
  end

  def self.send_email(...)
    EmailRenderer.sendmail("/", ...)
  rescue Net::SMTPSyntaxError
    raise CloverError.new(400, "InvalidRequest", "Invalid email address used")
  end

  def self.aws_tags(name, additional_tags = {}.freeze)
    [{key: "Ubicloud", value: Config.provider_resource_tag_value}, {key: "Name", value: name}].concat(additional_tags.map { |k, v| {key: k.to_s, value: v.to_s} })
  end

  def self.aws_tag_specifications(resource_type, name, additional_tags = {})
    [{resource_type:, tags: aws_tags(name, additional_tags)}]
  end

  def self.calculate_ips_v4
    Address
      .where { (family(:cidr) =~ 4) & (masklen(:cidr) !~ 32) }
      .distinct
      .select_order_map { set_masklen(:cidr, 16).as(:masked) }
      .join("\n")
  end
end
