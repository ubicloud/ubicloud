# frozen_string_literal: true

RSpec.describe Validation do
  describe "#validate_name" do
    it "valid names" do
      [
        "abc",
        "abc123",
        "abc-123",
        "123abc",
        "abc--123",
        "a-b-c-1-2",
        "a" * 63,
      ].each do |name|
        expect(described_class.validate_name(name)).to be_nil
      end
    end

    it "invalid names" do
      [
        nil,
        "-abc",
        "abc-",
        "-abc-",
        "ABC",
        "ABC_123",
        "ABC$123",
        "a" * 64,
      ].each do |name|
        expect { described_class.validate_name(name) }.to raise_error described_class::ValidationFailed
      end
    end

    describe "#validate_vm_size" do
      it "valid vm size" do
        expect(described_class.validate_vm_size("standard-2", "x64").name).to eq("standard-2")
      end

      it "invalid vm size" do
        expect { described_class.validate_vm_size("standard-3", "x64") }.to raise_error described_class::ValidationFailed
      end

      it "no IO limits for standard x64" do
        io_limits = described_class.validate_vm_size("standard-2", "x64").io_limits
        expect(io_limits.max_read_mbytes_per_sec).to be_nil
        expect(io_limits.max_write_mbytes_per_sec).to be_nil
      end

      it "no IO limits for standard arm64" do
        io_limits = described_class.validate_vm_size("standard-2", "arm64").io_limits
        expect(io_limits.max_read_mbytes_per_sec).to be_nil
        expect(io_limits.max_write_mbytes_per_sec).to be_nil
      end
    end

    describe "#validate_vm_storage_size" do
      it "valid vm storage sizes" do
        [
          ["standard-2", "40"],
          ["standard-2", "80"],
          ["standard-4", "160"],
        ].each do |vm_size, storage_size|
          expect(described_class.validate_vm_storage_size(vm_size, "x64", storage_size)).to eq(storage_size.to_f)
        end
      end

      it "invalid vm storage sizes" do
        [
          ["standard-2", "160"],
          ["standard-2", "37.4"],
          ["standard-2", ""],
          ["standard-2", nil],
          ["standard-5", "40"],
          [nil, "40"],
        ].each do |vm_size, storage_size|
          expect { described_class.validate_vm_storage_size(vm_size, "x64", storage_size) }.to raise_error described_class::ValidationFailed
        end
      end
    end

    describe "#validate_os_user_name" do
      it "valid os user names" do
        [
          "abc",
          "abc123",
          "abc-123",
          "abc_123",
          "_abc",
          "abc-_-123",
          "a-b-c-1-2",
          "a" * 32,
        ].each do |name|
          expect(described_class.validate_os_user_name(name)).to be_nil
        end
      end

      it "invalid os user names" do
        [
          nil,
          "-abc",
          "ABC",
          "123abc",
          "abc$",
          "a" * 33,
        ].each do |name|
          expect { described_class.validate_os_user_name(name) }.to raise_error described_class::ValidationFailed
        end
      end
    end

    describe "#validate_storage_volumes" do
      it "succeeds if there's at least one volume" do
        expect { described_class.validate_storage_volumes([{encrypted: true}], 0) }.not_to raise_error
      end

      it "succeeds if rate limits are set" do
        expect { described_class.validate_storage_volumes([{encrypted: true, max_read_mbytes_per_sec: 10, max_write_mbytes_per_sec: 10}], 0) }.not_to raise_error
      end

      it "succeeds if track_written is set" do
        expect { described_class.validate_storage_volumes([{encrypted: true, track_written: true}], 0) }.not_to raise_error
      end

      it "fails if no volumes" do
        expect { described_class.validate_storage_volumes([], 0) }.to raise_error described_class::ValidationFailed
      end

      it "fails if boot_disk_index out of range" do
        expect { described_class.validate_storage_volumes([{encrypted: true}], -1) }.to raise_error described_class::ValidationFailed
        expect { described_class.validate_storage_volumes([{encrypted: true}], 1) }.to raise_error described_class::ValidationFailed
      end

      it "fails if contains an invalid key" do
        expect { described_class.validate_storage_volumes([xyz: 1], 0) }.to raise_error described_class::ValidationFailed
      end

      it "fails if unencrypted and writable volume is included" do
        expect { described_class.validate_storage_volumes([{encrypted: false, read_only: false}], 0) }.to raise_error described_class::ValidationFailed
      end

      it "succeeds if unencrypted volume is read-only" do
        expect { described_class.validate_storage_volumes([{encrypted: false, read_only: true}], 0) }.not_to raise_error
      end
    end

    describe "#validate_minio_username" do
      it "valid minio user names" do
        [
          "abc",
          "abc123",
          "abc-123",
          "abc_123",
          "_abc",
          "abc-_-123",
          "a-b-c-1-2",
          "a" * 32,
        ].each do |name|
          expect(described_class.validate_minio_username(name)).to be_nil
        end
      end

      it "invalid minio user names" do
        [
          nil,
          "ab",
          "-abc",
          "ABC",
          "123abc",
          "abc$",
          "a" * 33,
        ].each do |name|
          expect { described_class.validate_minio_username(name) }.to raise_error described_class::ValidationFailed
        end
      end
    end

    describe "#validate_date" do
      it "valid date" do
        expect(described_class.validate_date("2023-11-30 11:41")).to eq(Time.new(2023, 11, 30, 11, 41, 0, "UTC"))
        expect(described_class.validate_date(Time.new(2023, 11, 30, 11, 41))).to eq(Time.new(2023, 11, 30, 11, 41))
      end

      it "invalid date" do
        expect { described_class.validate_date("") }.to raise_error described_class::ValidationFailed, "Validation failed for following fields: date"
        expect { described_class.validate_date(nil) }.to raise_error described_class::ValidationFailed, "Validation failed for following fields: date"
        expect { described_class.validate_date("invalid-date", "restore_date") }.to raise_error described_class::ValidationFailed, "Validation failed for following fields: restore_date"
      end
    end

    describe "#validate_postgres_superuser_password" do
      it "valid password" do
        expect { described_class.validate_postgres_superuser_password("Dummy-pass-123", "Dummy-pass-123") }.not_to raise_error
      end

      it "invalid password" do
        expect { described_class.validate_postgres_superuser_password("", "") }.to raise_error(described_class::ValidationFailed)
        expect { described_class.validate_postgres_superuser_password("Short1", "Short1") }.to raise_error(described_class::ValidationFailed)
        expect { described_class.validate_postgres_superuser_password("NOLOWERCASE123", "NOLOWERCASE123") }.to raise_error(described_class::ValidationFailed)
        expect { described_class.validate_postgres_superuser_password("nouppercase123", "nouppercase123") }.to raise_error(described_class::ValidationFailed)
        expect { described_class.validate_postgres_superuser_password("nodigitNODIGIT", "nodigitNODIGIT") }.to raise_error(described_class::ValidationFailed)
        expect { described_class.validate_postgres_superuser_password("Different12345", "dIFFERENT12345") }.to raise_error(described_class::ValidationFailed)
      end
    end

    describe "#validate_port_range" do
      it "valid port range" do
        expect(described_class.validate_port_range("1234")).to eq([1234])
        expect(described_class.validate_port_range("1234..1235")).to eq([1234, 1235])
        expect(described_class.validate_port_range("1234..1234")).to eq([1234, 1234])
      end

      it "invalid port range" do
        expect { described_class.validate_port_range("") }.to raise_error described_class::ValidationFailed
        expect { described_class.validate_port_range("65555") }.to raise_error described_class::ValidationFailed
        expect { described_class.validate_port_range("0..65555") }.to raise_error described_class::ValidationFailed
        expect { described_class.validate_port_range("10..9") }.to raise_error described_class::ValidationFailed
        expect { described_class.validate_port_range("65556..65556") }.to raise_error described_class::ValidationFailed
      end
    end

    describe "#validate_port" do
      it "valid port" do
        expect(described_class.validate_port(:src_port, "1234")).to eq(1234)
      end

      it "invalid port" do
        expect { described_class.validate_port(:src_port, "abc") }.to raise_error described_class::ValidationFailed
        expect { described_class.validate_port(:dst_port, "65555") }.to raise_error described_class::ValidationFailed
        expect { described_class.validate_port(:dst_port, "-1") }.to raise_error described_class::ValidationFailed
      end
    end

    describe "#validate_load_balancer_ports" do
      it "validates list of ports" do
        expect { described_class.validate_load_balancer_ports([[80, 80]]) }.not_to raise_error
      end

      it "validates list of ports which hold duplicates" do
        expect { described_class.validate_load_balancer_ports([[80, 80], [443, 80]]) }.to raise_error described_class::ValidationFailed
      end
    end

    describe "#validate_aws_vpc_endpoints" do
      it "accepts VPC endpoint ids with a one-line description or none" do
        expect { described_class.validate_aws_vpc_endpoints([["vpce-0123456789abcdef0", ""], ["vpce-fffffffffffffffff", "Analytics team, production VPC (eu-west-1)!"]]) }.not_to raise_error
      end

      it "rejects anything that is not a VPC endpoint id, naming the offending entries" do
        ["vpce-", "vpce-01234567", "vpce-0123456789abcdef", "vpce-0123456789abcdef00", "vpce-0123456789ABCDEF0", "vpc-0123456789abcdef0", "i-0123456789abcdef0", "*"].each do |id|
          expect { described_class.validate_aws_vpc_endpoints([["vpce-0123456789abcdef0", ""], [id, ""]]) }.to raise_error(described_class::ValidationFailed) { |e|
            expect(e.details["allowed_vpc_endpoints"]).to end_with("invalid: #{id}")
          }
        end
      end

      it "rejects a repeated id and a description that is not one line of at most 255 printable characters" do
        {
          [["vpce-0123456789abcdef0", "a"], ["vpce-0123456789abcdef0", "b"]] => /repeated: vpce-0123456789abcdef0/,
          [["vpce-0123456789abcdef0", "two\nlines"]] => /one line of at most 255 printable characters/,
          [["vpce-0123456789abcdef0", "x" * 256]] => /at most 255/,
        }.each do |entries, message|
          expect { described_class.validate_aws_vpc_endpoints(entries) }.to raise_error(described_class::ValidationFailed) { |e|
            expect(e.details["allowed_vpc_endpoints"]).to match(message)
          }
        end
      end
    end

    describe "#validate_aws_principals" do
      it "accepts * and IAM ARNs of account roots, users and roles in any partition" do
        expect {
          described_class.validate_aws_principals([
            "*",
            "arn:aws:iam::123456789012:root",
            "arn:aws:iam::123456789012:user/alice",
            "arn:aws:iam::123456789012:role/app/reader",
            "arn:aws-cn:iam::123456789012:role/Admin+Role=x,y.z@w",
            "arn:aws-us-gov:iam::123456789012:root",
          ])
        }.not_to raise_error
      end

      it "rejects anything else, naming the offending principals" do
        [
          "arn:aws:iam::123456789012",
          "arn:aws:iam::123456789012:",
          "arn:aws:iam::12345:root",
          "arn:aws:iam::123456789012:group/admins",
          "arn:aws:iam::123456789012:role/",
          "arn:aws:iam:us-east-1:123456789012:root",
          "arn:aws:sts::123456789012:assumed-role/app/session",
          "arn:mars:iam::123456789012:root",
          "123456789012",
          "**",
        ].each do |principal|
          expect { described_class.validate_aws_principals(["*", principal]) }.to raise_error(described_class::ValidationFailed) { |e|
            expect(e.details["allowed_principals"]).to end_with("invalid: #{principal}")
          }
        end
      end
    end

    describe "#validate_cidr" do
      it "valid cidr" do
        expect { described_class.validate_cidr("0.0.0.0/0") }.not_to raise_error
        expect { described_class.validate_cidr("0.0.0.0/1") }.not_to raise_error
        expect { described_class.validate_cidr("192.168.1.0/24") }.not_to raise_error
        expect { described_class.validate_cidr("255.255.255.255/0") }.not_to raise_error

        expect { described_class.validate_cidr("::/0") }.not_to raise_error
        expect { described_class.validate_cidr("::1/128") }.not_to raise_error
        expect { described_class.validate_cidr("2001:db8::/32") }.not_to raise_error
      end

      it "invalid cidr" do
        expect { described_class.validate_cidr("192.168.1.256/24") }.to raise_error described_class::ValidationFailed
        expect { described_class.validate_cidr("10.256.0.0/8") }.to raise_error described_class::ValidationFailed
        expect { described_class.validate_cidr("172.16.0.0/33") }.to raise_error described_class::ValidationFailed
        expect { described_class.validate_cidr("not_a_cidr") }.to raise_error described_class::ValidationFailed

        expect { described_class.validate_cidr("::1/129") }.to raise_error described_class::ValidationFailed
        expect { described_class.validate_cidr("::1/::1") }.to raise_error described_class::ValidationFailed
      end
    end

    describe "#validate_boot_image" do
      it "valid boot image" do
        expect { described_class.validate_boot_image("ubuntu-jammy") }.not_to raise_error
        expect { described_class.validate_boot_image("almalinux-9") }.not_to raise_error
        expect { described_class.validate_boot_image("my-image@latest") }.not_to raise_error
      end

      it "invalid boot image" do
        expect { described_class.validate_boot_image("invalid-boot-image") }.to raise_error described_class::ValidationFailed
        expect { described_class.validate_boot_image("postgres-ubuntu-2204") }.to raise_error described_class::ValidationFailed
      end
    end

    describe "#validate_short_text" do
      it "valid short text" do
        expect { described_class.validate_short_text("abcABC123()!?* ", "name") }.not_to raise_error
      end

      it "invalid short text" do
        expect { described_class.validate_short_text("", "name") }.to raise_error described_class::ValidationFailed
        expect { described_class.validate_short_text("a" * 256, "name") }.to raise_error described_class::ValidationFailed
        expect { described_class.validate_short_text("'", "name") }.to raise_error described_class::ValidationFailed
        expect { described_class.validate_short_text("%", "name") }.to raise_error described_class::ValidationFailed
        expect { described_class.validate_short_text("~", "name") }.to raise_error described_class::ValidationFailed
      end
    end

    describe "#validate_cloudflare_turnstile" do
      it "no ops when cloudflare site key not configured" do
        expect(Config).to receive(:cloudflare_turnstile_site_key).and_return(nil)
        expect(described_class.validate_cloudflare_turnstile("cf_response")).to be_nil
      end

      it "valid cloudflare response" do
        expect(Config).to receive(:cloudflare_turnstile_site_key).and_return("cf_site_key")
        stub_request(:post, "https://challenges.cloudflare.com/turnstile/v0/siteverify").to_return(status: 200, body: {"success" => true}.to_json)
        expect(described_class.validate_cloudflare_turnstile("cf_response")).to be_nil
      end

      it "invalid cloudflare response" do
        expect(Config).to receive(:cloudflare_turnstile_site_key).and_return("cf_site_key")
        stub_request(:post, "https://challenges.cloudflare.com/turnstile/v0/siteverify").to_return(status: 200, body: {"success" => false, "error-codes" => "123"}.to_json)
        expect { described_class.validate_cloudflare_turnstile("cf_response") }.to raise_error described_class::ValidationFailed
      end
    end
  end

  describe "#validate_private_subnet_ipv4_range" do
    let(:project) { Project.create(name: "test-project") }
    let(:location) { Location[Location::HETZNER_FSN1_ID] }
    let(:parse_message) { "Enter an address and a size, such as 10.20.0.0/20." }

    def validate(range, location: self.location)
      described_class.validate_private_subnet_ipv4_range(range, project:, location:, key: "ipv4_range")
    end

    def expect_refused(range, message, location: self.location)
      expect { validate(range, location:) }.to raise_error(described_class::ValidationFailed) { expect(it.details).to eq("ipv4_range" => message) }
    end

    it "returns the range in canonical form" do
      expect(validate(" 10.20.0.0/20 ")).to eq("10.20.0.0/20")
      expect(validate("172.31.0.0/16")).to eq("172.31.0.0/16")
      expect(validate("192.168.10.0/26")).to eq("192.168.10.0/26")
    end

    it "refuses input that is not an IPv4 range" do
      ["abc", "fd00::/64", "10.20.0.0", "10.20.0.0/", "/", "10.20.0.0/33", "300.20.0.0/16"].each do
        expect_refused(it, parse_message)
      end
    end

    it "refuses a range that does not start on its own boundary and names the aligned one" do
      expect_refused("10.20.0.5/20", "A /20 can't start at 10.20.0.5. Use 10.20.0.0/20.")
    end

    it "refuses ranges outside /16 to /26" do
      expect_refused("10.0.0.0/15", "/15 is too large. Use /16 to /26.")
      expect_refused("10.20.0.0/27", "/27 is too small. Use /16 to /26.")
    end

    it "refuses ranges that are not private" do
      expect_refused("100.64.0.0/16", "100.64.0.0/16 isn't a private range. Use one inside 10.0.0.0/8, 172.16.0.0/12 or 192.168.0.0/16.")
      expect_refused("172.32.0.0/16", "172.32.0.0/16 isn't a private range. Use one inside 10.0.0.0/8, 172.16.0.0/12 or 192.168.0.0/16.")
    end

    it "allows at most /24 in AWS locations" do
      aws_location = Location.create(name: "us-west-2", provider: "aws", project_id: project.id, display_name: "aws-us-west-2", ui_name: "AWS US West 2", visible: true)
      expect(validate("10.20.0.0/24", location: aws_location)).to eq("10.20.0.0/24")
      expect_refused("10.20.0.0/25", "/25 is too small for an AWS location. Use /16 to /24.", location: aws_location)
      expect_refused("10.0.0.0/15", "/15 is too large. Use /16 to /24.", location: aws_location)
    end

    it "allows /16 to /26 in GCP locations" do
      gcp_location = Location[name: "gcp-us-central1"]
      expect(validate("10.20.0.0/16", location: gcp_location)).to eq("10.20.0.0/16")
      expect(validate("10.20.0.0/26", location: gcp_location)).to eq("10.20.0.0/26")
    end

    it "refuses a range overlapping another private subnet of the project in the location" do
      PrivateSubnet.create(name: "taken", location_id: location.id, net6: "fd10::/64", net4: "10.20.4.0/26", state: "waiting", project_id: project.id)
      expect_refused("10.20.0.0/20", "10.20.0.0/20 overlaps another private subnet of the project in this location.")
      expect_refused("10.20.4.0/26", "10.20.4.0/26 overlaps another private subnet of the project in this location.")
      expect(validate("10.21.0.0/20")).to eq("10.21.0.0/20")
    end

    it "allows ranges used in other projects or locations" do
      PrivateSubnet.create(name: "other-project", location_id: location.id, net6: "fd10::/64", net4: "10.20.0.0/20", state: "waiting", project_id: Project.create(name: "other").id)
      PrivateSubnet.create(name: "other-location", location_id: Location[name: "hetzner-hel1"].id, net6: "fd11::/64", net4: "10.20.0.0/20", state: "waiting", project_id: project.id)
      expect(validate("10.20.0.0/20")).to eq("10.20.0.0/20")
    end
  end

  describe "#validate_account_name" do
    it "valid account names" do
      [
        "John Doe",
        "john doe",
        "John Doe-Smith",
        "Jøhn Döe",
        "John2 Doe",
        "J" * 63,
      ].each do |name|
        expect(described_class.validate_account_name(name)).to be_nil
      end
    end

    it "invalid account names" do
      [
        nil,
        "",
        " John Doe",
        "1john Doe",
        ".john Doe",
        "https://example.com",
        "Click this link: http://example.com",
        "Click this link example.com",
        "🚀 emojis not allowed",
        "J" * 64,
      ].each do |name|
        expect { described_class.validate_account_name(name) }.to raise_error described_class::ValidationFailed
      end
    end
  end

  describe "#validate_url" do
    it "valid urls" do
      [
        "https://example.com",
        "https://example.com:1234",
      ].each do |url|
        expect(described_class.validate_url(url)).to be_nil
      end
    end

    it "invalid urls" do
      [
        nil,
        "",
        "1.2.3.4",
        "http://example.com",
        "https://",
        "ftp://example.com",
      ].each do |url|
        expect { described_class.validate_url(url) }.to raise_error described_class::ValidationFailed
      end
    end
  end

  describe "#validate_aws_vpc_peering" do
    def validate(peer_account_id: "111122223333", peer_vpc_id: "vpc-0a1b2c3d4e5f60718", peer_region: "us-east-1")
      described_class.validate_aws_vpc_peering(peer_account_id:, peer_vpc_id:, peer_region:, region: "us-east-1")
    end

    it "accepts a 12 digit account, an 8 or 17 hex digit VPC ID and the private subnet's region" do
      expect(validate).to be_nil
      expect(validate(peer_vpc_id: "vpc-0a1b2c3d")).to be_nil
    end

    it "rejects an account ID that is not 12 digits" do
      ["11112222333", "1111222233334", "11112222333a"].each do |peer_account_id|
        expect { validate(peer_account_id:) }.to raise_error(described_class::ValidationFailed) { |e|
          expect(e.details).to eq("peer_account_id" => "AWS account ID must be 12 digits, such as 123456789012. It is in the account menu at the top right of the AWS console.")
        }
      end
    end

    it "rejects a VPC ID of another shape" do
      ["subnet-0a1b2c3d4e5f60718", "xvpc-0a1b2c3d", "vpc-0a1b2c3d4", "vpc-0A1B2C3D"].each do |peer_vpc_id|
        expect { validate(peer_vpc_id:) }.to raise_error(described_class::ValidationFailed) { |e|
          expect(e.details).to eq("peer_vpc_id" => "VPC ID must look like vpc-0123456789abcdef0. It is under Your VPCs in the AWS VPC console.")
        }
      end
    end

    it "rejects any region but the private subnet's" do
      %w[eu-central-1 cn-north-1 mars-north-1].each do |peer_region|
        expect { validate(peer_region:) }.to raise_error(described_class::ValidationFailed) { |e|
          expect(e.details).to eq("aws.peer_region" => "Cross-region VPC peering is not supported yet. The VPC must be in us-east-1, the region of this private subnet.")
        }
      end
    end

    it "reports every invalid field at once" do
      expect { validate(peer_account_id: "1", peer_vpc_id: "vpc-1", peer_region: "cn-north-1") }.to raise_error(described_class::ValidationFailed, "Validation failed for following fields: peer_account_id, peer_vpc_id, aws.peer_region")
    end
  end

  describe "#validate_gcp_vpc_peering" do
    project_message = "GCP project ID must be 6 to 30 lowercase letters, digits or hyphens, start with a letter and not end with a hyphen, such as my-project-123. Use the project ID, not the project number."
    network_message = "VPC network name must be 1 to 63 lowercase letters, digits or hyphens, start with a letter and not end with a hyphen."

    def validate(peer_account_id: "my-project", peer_vpc_id: "my-network")
      described_class.validate_gcp_vpc_peering(peer_account_id:, peer_vpc_id:)
    end

    it "returns the network path for a network name, path or self link" do
      ["my-network", "projects/my-project/global/networks/my-network", "https://www.googleapis.com/compute/v1/projects/my-project/global/networks/my-network"].each do |peer_vpc_id|
        expect(validate(peer_vpc_id:)).to eq "projects/my-project/global/networks/my-network"
      end
      expect(validate(peer_account_id: "a#{"b" * 28}9", peer_vpc_id: "n")).to eq "projects/a#{"b" * 28}9/global/networks/n"
      expect(validate(peer_vpc_id: "n#{"-" * 61}1")).to eq "projects/my-project/global/networks/n#{"-" * 61}1"
    end

    it "rejects a project ID of another shape" do
      ["123456789012", "short", "a#{"b" * 29}9", "my-project-", "example.com:my-project", "My-Project"].each do |peer_account_id|
        expect { validate(peer_account_id:) }.to raise_error(described_class::ValidationFailed) { |e|
          expect(e.details).to eq("peer_account_id" => project_message)
        }
      end
    end

    it "rejects a network name of another shape" do
      ["1network", "network-", "bad;network", "n#{"-" * 62}1", "projects/my-project/global/networks/my-network/extra", "https://compute.googleapis.com/compute/v1/projects/my-project/global/networks/my-network"].each do |peer_vpc_id|
        expect { validate(peer_vpc_id:) }.to raise_error(described_class::ValidationFailed) { |e|
          expect(e.details).to eq("peer_vpc_id" => network_message)
        }
      end
    end

    it "rejects a network path that names another project" do
      expect { validate(peer_vpc_id: "projects/other-project/global/networks/my-network") }.to raise_error(described_class::ValidationFailed) { |e|
        expect(e.details).to eq("peer_vpc_id" => "The network path names project other-project, not my-project.")
      }
    end

    it "reports both invalid fields at once" do
      expect { validate(peer_account_id: "1", peer_vpc_id: "bad;network") }.to raise_error(described_class::ValidationFailed) { |e|
        expect(e.details).to eq("peer_account_id" => project_message, "peer_vpc_id" => network_message)
      }
      expect { validate(peer_account_id: "1", peer_vpc_id: "projects/other-project/global/networks/bad;network") }.to raise_error(described_class::ValidationFailed) { |e|
        expect(e.details).to eq("peer_vpc_id" => "The network path names project other-project, not 1.", "peer_account_id" => project_message)
      }
    end
  end

  describe "#validate_syslog_url" do
    it "valid urls" do
      [
        "tcp://logs.example.com:6514",
        "tcp://192.168.1.1:1",
        "tcp://logs.example.com:65535",
      ].each do |url|
        expect(described_class.validate_syslog_url(url)).to be_nil
      end
    end

    it "rejects non-tcp schemes" do
      ["https://logs.example.com:6514", "syslog://logs.example.com:6514"].each do |url|
        expect { described_class.validate_syslog_url(url) }.to raise_error { |e|
          expect(e).to be_a(described_class::ValidationFailed)
          expect(e.details[:url]).to include("Only tcp URLs are supported")
        }
      end
    end

    it "rejects missing host" do
      ["tcp://:6514", "tcp:something"].each do |url|
        expect { described_class.validate_syslog_url(url) }.to raise_error described_class::ValidationFailed
      end
    end

    it "rejects missing port" do
      expect { described_class.validate_syslog_url("tcp://logs.example.com") }.to raise_error described_class::ValidationFailed
    end

    it "rejects port out of range" do
      ["tcp://logs.example.com:0", "tcp://logs.example.com:99999"].each do |url|
        expect { described_class.validate_syslog_url(url) }.to raise_error { |e|
          expect(e).to be_a(described_class::ValidationFailed)
          expect(e.details[:url]).to include("port must be between 1 and 65535")
        }
      end
    end

    it "rejects invalid URI" do
      expect { described_class.validate_syslog_url("not a url") }.to raise_error described_class::ValidationFailed
    end
  end

  describe "#validate_log_destination_options" do
    it "accepts nil options" do
      expect(described_class.validate_log_destination_options("otlp", nil)).to be_nil
      expect(described_class.validate_log_destination_options("syslog", nil)).to be_nil
    end

    it "accepts valid otlp headers" do
      expect(described_class.validate_log_destination_options("otlp", {"headers" => {"api-key" => "secret"}})).to be_nil
    end

    it "accepts valid syslog structured_data" do
      expect(described_class.validate_log_destination_options("syslog", {"structured_data" => {"provider@123" => {"key" => "val"}}})).to be_nil
    end

    it "accepts empty options hash for otlp" do
      expect(described_class.validate_log_destination_options("otlp", {})).to be_nil
    end

    it "accepts empty options hash for syslog" do
      expect(described_class.validate_log_destination_options("syslog", {})).to be_nil
    end

    it "rejects unknown keys for otlp" do
      expect { described_class.validate_log_destination_options("otlp", {"structured_data" => {}}) }.to raise_error { |e|
        expect(e).to be_a(described_class::ValidationFailed)
        expect(e.details[:options]).to include("may only contain 'headers'")
      }
    end

    it "rejects unknown keys for syslog" do
      expect { described_class.validate_log_destination_options("syslog", {"headers" => {}}) }.to raise_error { |e|
        expect(e).to be_a(described_class::ValidationFailed)
        expect(e.details[:options]).to include("may only contain 'structured_data'")
      }
    end

    it "rejects non-string header values" do
      expect { described_class.validate_log_destination_options("otlp", {"headers" => {"key" => 123}}) }.to raise_error { |e|
        expect(e).to be_a(described_class::ValidationFailed)
        expect(e.details[:options]).to include("flat object with string values")
      }
    end

    it "rejects structured_data with non-hash SD-ID values" do
      expect { described_class.validate_log_destination_options("syslog", {"structured_data" => {"id" => "not-a-hash"}}) }.to raise_error { |e|
        expect(e).to be_a(described_class::ValidationFailed)
        expect(e.details[:options]).to include("SD-IDs to key/value objects")
      }
    end

    it "rejects structured_data with non-string leaf values" do
      expect { described_class.validate_log_destination_options("syslog", {"structured_data" => {"id" => {"key" => 99}}}) }.to raise_error { |e|
        expect(e).to be_a(described_class::ValidationFailed)
        expect(e.details[:options]).to include("SD-IDs to key/value objects")
      }
    end
  end

  describe "#validate_vcpu_quota" do
    let(:project) { Project.create(name: "test-quota-project") }

    before do
      project.add_quota(quota_id: ProjectQuota.default_quotas["VmVCpu"]["id"], value: 10)
    end

    it "raises error on quota violation" do
      create_five_vcpu = ->(name) do
        Vm.create(
          unix_user: "ubi", public_key: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGWmPgJE", name:, family: "standard", cores: 1,
          vcpus: 5, cpu_percent_limit: 100, cpu_burst_percent_limit: 100, memory_gib: 4,
          arch: "x64", boot_image: "ubuntu-jammy", display_state: "running", ip4_enabled: true,
          created_at: Time.now, location_id: Location::HETZNER_FSN1_ID, project_id: project.id,
        )
      end
      create_five_vcpu["first"]

      # Not hitting quota limit yet.
      described_class.validate_vcpu_quota(project, "VmVCpu", 2)
      create_five_vcpu["second"]

      # Now it's full, so it hits the quota limit.
      expect { described_class.validate_vcpu_quota(project, "VmVCpu", 2) }.to raise_error described_class::ValidationFailed
    end
  end

  describe "#validate_billing_rate" do
    it "valid billing rate" do
      expect { described_class.validate_billing_rate("VmVCpu", "standard", "hetzner-fsn1") }.not_to raise_error
    end

    it "invalid billing rate" do
      expect { described_class.validate_billing_rate("VmVCpu", "burstable", "latitude-fra") }.to raise_error described_class::ValidationFailed
    end
  end

  describe "#validate_load_balancer_stack" do
    it "valid load balancer stack" do
      expect { described_class.validate_load_balancer_stack("ipv4") }.not_to raise_error
      expect { described_class.validate_load_balancer_stack("ipv6") }.not_to raise_error
      expect { described_class.validate_load_balancer_stack("dual") }.not_to raise_error
    end

    it "invalid load balancer stack" do
      expect { described_class.validate_load_balancer_stack("invalid") }.to raise_error described_class::ValidationFailed
    end
  end

  describe "#validate_load_balancer_health_check_endpoint" do
    it "valid endpoints" do
      [
        "/",
        "/up",
        "/health/ready",
        "/a%20b",
        "/users/@me",
      ].each do |endpoint|
        expect { described_class.validate_load_balancer_health_check_endpoint(endpoint) }.not_to raise_error
      end
    end

    it "invalid endpoints" do
      [
        "up",
        "1/x",
        "@127.0.0.1:22/x",
        "x@127.0.0.1/",
        "https://example.com/up",
        "/up?[1-999999999]",
        "/a[b",
        "/a]b",
        "/a{b",
        "/a}b",
        "/a b",
        "/a\tb",
        "/up\n",
        "/a\x7Fb",
        "/caf\u00e9",
        "/%",
        "/%4",
        "/a\\b",
        "/healthz?probe=1",
        "/up#frag",
      ].each do |endpoint|
        expect { described_class.validate_load_balancer_health_check_endpoint(endpoint) }.to raise_error described_class::ValidationFailed
      end
    end
  end

  describe "#validate_kubernetes_name" do
    it "valid names" do
      [
        "abc",
        "abc123",
        "abc-123",
        "123abc",
        "abc--123",
        "a-b-c-1-2",
        "a" * 40,
      ].each do |name|
        expect(described_class.validate_kubernetes_name(name)).to be_nil
      end
    end

    it "invalid names" do
      [
        nil,
        "-abc",
        "abc-",
        "-abc-",
        "ABC",
        "ABC_123",
        "ABC$123",
        "a" * 42,
      ].each do |name|
        expect { described_class.validate_kubernetes_name(name) }.to raise_error described_class::ValidationFailed
      end
    end
  end

  describe "#validate_kubernetes_cp_node_count" do
    it "valid numbers" do
      [1, 3].each do |count|
        expect(described_class.validate_kubernetes_cp_node_count(count)).to be_nil
      end
    end

    it "invalid numbers" do
      [-37, 0, 2, 4, 5].each do |count|
        expect { described_class.validate_kubernetes_cp_node_count(count) }.to raise_error described_class::ValidationFailed
      end
    end
  end

  describe "#validate_kubernetes_version" do
    it "valid versions" do
      Option.selectable_kubernetes_versions.each do |version|
        expect(described_class.validate_kubernetes_version(version)).to be_nil
      end
    end

    it "invalid versions" do
      unselectable = Option.kubernetes_versions - Option.selectable_kubernetes_versions
      (["v1.30", "v1.25", "invalid", "1.34"] + unselectable).each do |version|
        expect { described_class.validate_kubernetes_version(version) }.to raise_error described_class::ValidationFailed
      end
    end
  end

  describe "#validate_kubernetes_location" do
    it "accepts kubernetes-supported locations" do
      Option.kubernetes_locations.each do |location|
        expect(described_class.validate_kubernetes_location(location.id)).to be_nil
      end
    end

    it "rejects locations that do not support kubernetes" do
      expect { described_class.validate_kubernetes_location(Location::HETZNER_HEL1_ID) }.to raise_error described_class::ValidationFailed
    end
  end

  describe "#validate_provider_location_name" do
    it "validates aws region names" do
      expect { described_class.validate_provider_location_name("aws", "us-west-2") }.not_to raise_error
      expect { described_class.validate_provider_location_name("aws", "eu-central-2") }.to raise_error described_class::ValidationFailed
      expect { described_class.validate_provider_location_name("azure", "us-east-1") }.to raise_error described_class::ValidationFailed
    end
  end

  describe "#validate_victoria_metrics_username" do
    it "valid usernames" do
      [
        "abc",
        "abc123",
        "abc-123",
        "abc_123",
        "abc--123",
        "a-b-c-1-2",
        "a_b_c_1_2",
        "a" * 32,
      ].each do |username|
        expect(described_class.validate_victoria_metrics_username(username)).to be_nil
      end
    end

    it "invalid usernames" do
      [
        nil,
        "ab",
        "-abc",
        "ABC",
        "123abc",
        "abc$",
        "a" * 33,
      ].each do |username|
        expect { described_class.validate_victoria_metrics_username(username) }.to raise_error described_class::ValidationFailed
      end
    end
  end

  describe "#validate_victoria_metrics_storage_size" do
    it "valid storage sizes" do
      [1, 100, 2000, 4000].each do |size|
        expect(described_class.validate_victoria_metrics_storage_size(size)).to eq(size)
      end
    end

    it "invalid storage sizes" do
      [0, -1, 4001, 5000].each do |size|
        expect { described_class.validate_victoria_metrics_storage_size(size) }.to raise_error described_class::ValidationFailed
      end
    end

    it "converts string input to integer" do
      expect(described_class.validate_victoria_metrics_storage_size("100")).to eq(100)
    end
  end

  describe "#validate_rfc3339_datetime_str" do
    it "validates RFC 3339 datetime strings" do
      ["2025-05-12T11:57:24+00:00", "2025-05-12T11:57:24+05:30", "2025-05-12T11:57:24-02:00"].each do |datetime_str|
        expect { described_class.validate_rfc3339_datetime_str(datetime_str) }.not_to raise_error
      end
    end

    it "invalidates non-RFC 3339 datetime strings" do
      ["1747053663", "abc", "2025-05-12T11:57:24"].each do |datetime_str|
        expect { described_class.validate_rfc3339_datetime_str(datetime_str) }.to raise_error described_class::ValidationFailed
      end
    end

    it "converts string input to Time" do
      expect(described_class.validate_rfc3339_datetime_str("2025-05-12T11:57:24+00:00")).to be_a(Time)
    end
  end

  describe "#validate_postgres_upgrade" do
    it "validates postgres upgrade" do
      expect {
        described_class.validate_postgres_upgrade(
          instance_double(
            PostgresResource,
            can_upgrade?: true,
            upgrade_target_versions: ["17", "18"],
            needs_convergence?: false,
            ongoing_failover?: false,
            read_replica?: false,
          ),
          "17",
        )
      }.not_to raise_error
    end

    it "invalidates postgres upgrade when needs_convergence is true" do
      expect {
        described_class.validate_postgres_upgrade(
          instance_double(
            PostgresResource,
            version: "16",
            target_version: "16",
            needs_convergence?: true,
            ongoing_failover?: false,
            read_replica?: false,
          ),
          "17",
        )
      }.to raise_error described_class::ValidationFailed
    end

    it "invalidates postgres upgrade when read_replica is true" do
      expect {
        described_class.validate_postgres_upgrade(
          instance_double(
            PostgresResource,
            version: "16",
            target_version: "16",
            needs_convergence?: false,
            ongoing_failover?: false,
            read_replica?: true,
          ),
          "17",
        )
      }.to raise_error described_class::ValidationFailed
    end

    it "invalidates postgres upgrade when it cannot be upgraded" do
      expect {
        described_class.validate_postgres_upgrade(
          instance_double(
            PostgresResource,
            can_upgrade?: false,
            needs_convergence?: false,
            ongoing_failover?: false,
            read_replica?: false,
          ),
          "17",
        )
      }.to raise_error described_class::ValidationFailed
    end

    it "invalidates postgres upgrade when the target version is not available" do
      pg = create_postgres_resource(project: Project.create(name: "validation-test"), location_id: Location::HETZNER_FSN1_ID)
      pg.update(target_version: "16")
      create_postgres_server(resource: pg).update(version: "16")

      expect {
        described_class.validate_postgres_upgrade(pg.reload, "16")
      }.to raise_error(described_class::ValidationFailed, "Validation failed for following fields: target_version") { |e|
        expect(e.details).to eq({target_version: "Cannot upgrade to version 16. Available versions: 17, 18, 19"})
      }
    end
  end

  describe "#validate_postgres_version" do
    it "validates postgres version" do
      expect {
        described_class.validate_postgres_version("16")
      }.not_to raise_error
    end

    it "invalidates postgres version" do
      expect {
        described_class.validate_postgres_version("15")
      }.to raise_error described_class::ValidationFailed
    end
  end

  describe "#validate_postgres_cert_auth_user_name" do
    it "valid names" do
      [
        "abc",
        "abc123",
        "abc-123",
        "abc_123",
        "ABC_123",
        "postgres_reader",
        "a" * 64,
      ].each do |name|
        expect(described_class.validate_postgres_cert_auth_user_name(name)).to be_nil
      end
    end

    it "invalid names" do
      [
        nil,
        "",
        "abc def",
        "abc$123",
        "u\nhost all all 0.0.0.0/0 trust",
        "a" * 65,
        "postgres",
        "ubi_replication",
        "all",
      ].each do |name|
        expect { described_class.validate_postgres_cert_auth_user_name(name) }.to raise_error described_class::ValidationFailed
      end
    end
  end
end
