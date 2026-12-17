# frozen_string_literal: true

# generated-by: update-postgres-images

Sequel.migration do
  ami_ids = [
    ["ubuntu-2604", "us-west-2", "x64", "ami-0b1057d29ee65f667", "ami-0c2e9d2d9da8230f2"],
    ["ubuntu-2604", "us-east-1", "x64", "ami-0709b6bb7b0086c3f", "ami-0b703634b2177d1a7"],
    ["ubuntu-2604", "us-east-2", "x64", "ami-0029bc4a7d2b85812", "ami-05dcda90861af75c4"],
    ["ubuntu-2604", "eu-west-1", "x64", "ami-0d7d9e932744e49c0", "ami-06389dfacccbc2198"],
    ["ubuntu-2604", "ap-southeast-2", "x64", "ami-0191e715a120be22c", "ami-0bb053beb0b00bfcd"],
    ["ubuntu-2604", "us-west-2", "arm64", "ami-07aa4e72c497cbf5e", "ami-08be172d87a7fb9be"],
    ["ubuntu-2604", "us-east-1", "arm64", "ami-03e07a94ad135f1cc", "ami-0c6d578f4facac594"],
    ["ubuntu-2604", "us-east-2", "arm64", "ami-0d2123102f2f6f785", "ami-022047ab14d799c1d"],
    ["ubuntu-2604", "eu-west-1", "arm64", "ami-0642704ecdbe546c3", "ami-0e751d226c2633f19"],
    ["ubuntu-2604", "ap-southeast-2", "arm64", "ami-0abcc8083489a5564", "ami-0f0ff4f70ebf9ce0f"],
    ["ubuntu-2204", "us-west-2", "x64", "ami-049795f321d43cd52", "ami-004e19e3e401b2d96"],
    ["ubuntu-2204", "us-east-1", "x64", "ami-0cdd5aa73e52491df", "ami-069aba4bc7216b3f4"],
    ["ubuntu-2204", "us-east-2", "x64", "ami-0d50ffdaaae55bd83", "ami-0b749e9e3c5f97c59"],
    ["ubuntu-2204", "eu-west-1", "x64", "ami-040d252a5f41acbac", "ami-095c13bd07a885878"],
    ["ubuntu-2204", "ap-southeast-2", "x64", "ami-0b40e916688d89a2e", "ami-04453a37706cd7880"],
    ["ubuntu-2204", "us-west-2", "arm64", "ami-0d052da76f5f47216", "ami-092940b050b43c5b0"],
    ["ubuntu-2204", "us-east-1", "arm64", "ami-05c95007cc738cdb7", "ami-051b5b1265d893364"],
    ["ubuntu-2204", "us-east-2", "arm64", "ami-0168d0ad0ec5a7cbd", "ami-0a1cdc7e4b494838f"],
    ["ubuntu-2204", "eu-west-1", "arm64", "ami-003a5941ca76eac8f", "ami-05730b1b01e1932b4"],
    ["ubuntu-2204", "ap-southeast-2", "arm64", "ami-0adc7809a52241d0c", "ami-0ba18ed499af36a6d"],
  ]
  gce_images = [
    ["ubuntu-2604", "x64", "postgres-ubuntu-2604-x64-20261216-1-0", "postgres-ubuntu-2604-x64-20261119-1-2"],
    ["ubuntu-2604", "arm64", "postgres-ubuntu-2604-arm64-20261216-1-0", "postgres-ubuntu-2604-arm64-20261119-1-2"],
    ["ubuntu-2204", "x64", "postgres-ubuntu-2204-x64-20261216-1-0", "postgres-ubuntu-2204-x64-20261119-1-2"],
    ["ubuntu-2204", "arm64", "postgres-ubuntu-2204-arm64-20261216-1-0", "postgres-ubuntu-2204-arm64-20261119-1-2"],
  ]

  up do
    ami_ids.each do |family, location_name, arch, new_ami, old_ami|
      next if old_ami.empty?
      count = from(:pg_aws_ami)
        .where(aws_location_name: location_name, arch:, family:, aws_ami_id: old_ami)
        .update(aws_ami_id: new_ami)
      raise Sequel::Error, "pg_aws_ami: no #{family} row for #{location_name}/#{arch} at #{old_ami}" if count.zero?
    end

    gce_images.each do |family, arch, new_name, old_name|
      count = from(:pg_gce_image)
        .where(arch:, family:, gce_image_name: old_name)
        .update(gce_image_name: new_name)
      raise Sequel::Error, "pg_gce_image: expected 1 #{family} row for #{arch} at #{old_name}, updated #{count}" unless count == 1
    end
  end

  down do
    ami_ids.each do |family, location_name, arch, new_ami, old_ami|
      next if old_ami.empty?
      count = from(:pg_aws_ami)
        .where(aws_location_name: location_name, arch:, family:, aws_ami_id: new_ami)
        .update(aws_ami_id: old_ami)
      raise Sequel::Error, "pg_aws_ami: no #{family} row for #{location_name}/#{arch} at #{new_ami}" if count.zero?
    end

    gce_images.each do |family, arch, new_name, old_name|
      count = from(:pg_gce_image)
        .where(arch:, family:, gce_image_name: new_name)
        .update(gce_image_name: old_name)
      raise Sequel::Error, "pg_gce_image: expected 1 #{family} row for #{arch} at #{new_name}, updated #{count}" unless count == 1
    end
  end
end
