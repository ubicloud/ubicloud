#!/usr/bin/env ruby
# frozen_string_literal: true

# Log-grep teardown of GCP resources created by the e2e suite.
#
# Each successful GCP create emits a `Clog.emit` log line into foreman.log
# of the form `"<key>":"<name>"` (or `"<key>":"<name>@<scope>"` for
# region/zone-scoped resources). We harvest the names per key and call
# `gcloud delete` for each one.
#
# GCP holds ghost references for minutes after a parent resource dies:
# tag bindings of deleted instances block tag value deletion, an
# undeleted value blocks its key, and lingering interface references
# block subnet and network deletion. A single immediate pass therefore
# fails for most of a wedged run's resources, so failed deletes are
# retried in dependency order across multiple passes with a pause in
# between. 404s count as already-deleted. Anything still alive after the
# last pass is reported loudly as LEAKED.
#
# The log has no line for an instance whose create was still in flight
# when the control plane stopped. Every instance carries the label
# ubicloud=<run id>, so this run's instances are also listed by that
# label and deleted with the logged ones. No other run stamps this
# run's id, so the label never selects another run's instance.
#
# The log-grep phase only sees this run's resources; a run whose
# cleanup died leaks its names forever, since later runs grep only
# their own logs. A second phase therefore sweeps the project for
# ubicloud-flavored resources older than STALE_AFTER, or
# STALE_INSTANCE_AFTER for instances, oldest first, capped per
# category so a backlog drains across runs.
#
# Expects:
#   ENV["GCP_PROJECT_ID"]      -- project to operate against
#   ENV["GITHUB_RUN_ID"]       -- this run's id; instances carry it as the label "ubicloud"
#   ENV["FOREMAN_LOG"]         -- path to foreman.log (default: foreman.log)
#   gcloud is on PATH and already authenticated.

require "json"
require "open3"

FOREMAN_LOG = ENV["FOREMAN_LOG"] || "foreman.log"
PROJECT = ENV.fetch("GCP_PROJECT_ID")
RUN_ID = ENV.fetch("GITHUB_RUN_ID")
RETRY_PASSES = Integer(ENV["RETRY_PASSES"] || 3)
RETRY_SLEEP = Integer(ENV["RETRY_SLEEP"] || 75)
# The cleanup-gcp job times out at 20 minutes; stop the opportunistic
# stale sweep well before that and let the next run drain the rest.
CLEANUP_DEADLINE = Time.now + Integer(ENV["CLEANUP_BUDGET_SEC"] || 14 * 60)

# Run a gcloud subcommand. Returns :ok, :gone (already deleted), :skip
# (terminal failure, do not retry), or :failed (transient, retry).
def run_gcloud(args)
  stdout, stderr, status = Open3.capture3("gcloud", *args, "--quiet")
  print stdout unless stdout.empty?
  return :ok if status.success?
  return :gone if /NOT_FOUND|was not found|does not exist|404/i.match?(stderr)

  brief = stderr.lines.find { |l| /ERROR|FAILED|PERMISSION|RESOURCE|in use|exhausted/i.match?(l) } || stderr.lines.first
  # PERMISSION_DENIED on a delete is terminal: GCP reports tag keys we
  # can no longer see as PERMISSION_DENIED rather than NOT_FOUND, so
  # this is usually an already-deleted resource, and otherwise it is one
  # we are genuinely not allowed to delete. Either way retrying only
  # burns the cleanup budget, so log it and move on.
  if /PERMISSION_DENIED|does not have permission|may not exist/i.match?(stderr)
    puts "  SKIP: gcloud #{args.join(" ")}: #{brief&.strip}"
    return :skip
  end
  puts "  WARN: gcloud #{args.join(" ")} failed: #{brief&.strip}"
  :failed
end

def gcloud_json(*args)
  stdout, stderr, status = Open3.capture3("gcloud", *args, "--format=json")
  return JSON.parse(stdout) if status.success?
  puts "WARN: gcloud #{args.join(" ")} failed: #{stderr.strip}"
  []
rescue JSON::ParserError
  []
end

# Execute jobs ({desc:, args:}) in order; retry failures across passes.
# With a deadline, stop issuing deletes once it passes and defer the
# rest, so a large backlog cannot run the job into its timeout.
def drain(jobs, passes: RETRY_PASSES, sleep_between: RETRY_SLEEP, deadline: nil)
  pending = jobs
  remaining = passes
  while remaining.positive?
    failed = []
    out_of_time = false
    pending.each_with_index do |job, idx|
      if deadline && Time.now >= deadline
        puts "Time budget reached; deferring #{pending.size - idx} resources to the next run"
        out_of_time = true
        break
      end
      puts job[:desc]
      failed << job if run_gcloud(job[:args]) == :failed
    end
    return if out_of_time
    pending = failed
    return if pending.empty?
    remaining -= 1
    if remaining.positive?
      puts "#{pending.size} deletes failed; retrying in #{sleep_between}s (ghost references clear asynchronously)"
      sleep sleep_between
    end
  end

  puts "LEAKED: #{pending.size} resources survived #{passes} delete passes:"
  pending.each { |j| puts "  #{j[:desc]}" }
end

# Extract every unique value of `"key":"VALUE"` from foreman.log. Returns
# an empty array if the key never appears (zero matches is not an error).
def extract_names(key)
  return [] unless File.exist?(FOREMAN_LOG)
  pattern = /"#{Regexp.escape(key)}":"([^"]+)"/
  names = Set.new
  File.foreach(FOREMAN_LOG) do |line|
    line.scan(pattern) { |m| names << m.first }
  end
  names.to_a
end

# `name@scope` encoding: split on `@`. Skip malformed entries (no `@`)
# rather than passing the full string as both name and scope (which would
# produce silently wrong delete args). Returns [name, scope] or nil.
def split_scoped(entry)
  return nil unless entry.include?("@")
  name, scope = entry.split("@", 2)
  return nil if name.empty? || scope.empty?
  [name, scope]
end

def section(label, names)
  if names.empty?
    puts "No #{label} found in foreman.log"
    return false
  end
  puts "#{label}:"
  names.each { |n| puts "  #{n}" }
  true
end

abort "set GCP_PROJECT_ID" if PROJECT.to_s.empty?
abort "GITHUB_RUN_ID must be a GitHub run id" unless RUN_ID.match?(/\A[0-9]+\z/)

puts "#{FOREMAN_LOG} not found; skipping log-grep phase" unless File.exist?(FOREMAN_LOG)

# Build the delete queue in dependency order:
#   1. instances              (hold static IPs and tag bindings)
#   2. firewall policy associations  (block fw policy delete)
#   3. firewall policies      (must be gone before VPC delete)
#   4. tag values, then tag keys (values must be empty before keys; firewall
#      tag keys reference the VPC via purpose_data so they must clear first)
#   5. static IPs             (now unattached)
#   6. network peerings       (block VPC delete)
#   7. subnets                (block VPC delete)
#   8. VPCs                   (need peerings, subnets + fw policies gone)
#   9. service accounts       (independent)
#  10. GCS buckets            (independent)
jobs = []

labeled = gcloud_json("compute", "instances", "list", "--project=#{PROJECT}", "--filter=labels.ubicloud=#{RUN_ID}")
  .map { |i| "#{i["name"]}@#{i["zone"].split("/").last}" }
puts "#{labeled.size} instances carry the label ubicloud=#{RUN_ID}"
instances = extract_names("gcp_instance_created") | labeled
if section("GCE instances", instances)
  instances.each do |entry|
    parts = split_scoped(entry)
    next puts "  WARN: skipping malformed instance entry: #{entry}" unless parts
    name, zone = parts
    jobs << {desc: "Deleting instance #{name} in #{zone}",
             args: ["compute", "instances", "delete", name, "--zone=#{zone}", "--project=#{PROJECT}"]}
  end
end

assocs = extract_names("gcp_firewall_policy_association_created")
if section("Firewall policy associations", assocs)
  assocs.each do |entry|
    parts = split_scoped(entry)
    next puts "  WARN: skipping malformed association entry: #{entry}" unless parts
    assoc_name, policy_name = parts
    jobs << {desc: "Removing association #{assoc_name} from #{policy_name}",
             args: ["compute", "network-firewall-policies", "associations", "delete",
               "--firewall-policy=#{policy_name}", "--name=#{assoc_name}",
               "--project=#{PROJECT}", "--global-firewall-policy"]}
  end
end

fwpolicies = extract_names("gcp_firewall_policy_created")
if section("Firewall policies", fwpolicies)
  fwpolicies.each do |policy|
    jobs << {desc: "Deleting firewall policy #{policy}",
             args: ["compute", "network-firewall-policies", "delete", policy,
               "--project=#{PROJECT}", "--global"]}
  end
end

tag_values = extract_names("gcp_tag_value_created")
if section("Tag values", tag_values)
  tag_values.each do |tv|
    jobs << {desc: "Deleting tag value #{tv}",
             args: ["resource-manager", "tags", "values", "delete", tv]}
  end
end

tag_keys = extract_names("gcp_tag_key_created")
if section("Tag keys", tag_keys)
  tag_keys.each do |tk|
    jobs << {desc: "Deleting tag key #{tk}",
             args: ["resource-manager", "tags", "keys", "delete", tk]}
  end
end

ips = extract_names("gcp_static_ip_created")
if section("Static IPs", ips)
  ips.each do |entry|
    parts = split_scoped(entry)
    next puts "  WARN: skipping malformed static IP entry: #{entry}" unless parts
    ip_name, region = parts
    jobs << {desc: "Releasing IP #{ip_name} in #{region}",
             args: ["compute", "addresses", "delete", ip_name, "--region=#{region}", "--project=#{PROJECT}"]}
  end
end

peerings = extract_names("gcp_network_peering_created")
if section("Network peerings", peerings)
  peerings.each do |entry|
    parts = split_scoped(entry)
    next puts "  WARN: skipping malformed peering entry: #{entry}" unless parts
    peering_name, network = parts
    jobs << {desc: "Deleting peering #{peering_name} on #{network}",
             args: ["compute", "networks", "peerings", "delete", peering_name, "--network=#{network}", "--project=#{PROJECT}"]}
  end
end

subnets = extract_names("gcp_subnet_created")
if section("Subnets", subnets)
  subnets.each do |entry|
    parts = split_scoped(entry)
    next puts "  WARN: skipping malformed subnet entry: #{entry}" unless parts
    subnet_name, region = parts
    jobs << {desc: "Deleting subnet #{subnet_name} in #{region}",
             args: ["compute", "networks", "subnets", "delete", subnet_name, "--region=#{region}", "--project=#{PROJECT}"]}
  end
end

vpcs = extract_names("gcp_vpc_created")
if section("VPC networks", vpcs)
  vpcs.each do |vpc|
    jobs << {desc: "Deleting VPC #{vpc}",
             args: ["compute", "networks", "delete", vpc, "--project=#{PROJECT}"]}
  end
end

sas = extract_names("gcp_service_account_created")
if section("Service accounts", sas)
  sas.each do |sa|
    jobs << {desc: "Deleting SA #{sa}",
             args: ["iam", "service-accounts", "delete", sa, "--project=#{PROJECT}"]}
  end
end

buckets = extract_names("gcp_gcs_bucket_created")
if section("GCS buckets", buckets)
  buckets.each do |bucket|
    jobs << {desc: "Deleting bucket gs://#{bucket}",
             args: ["storage", "rm", "-r", "gs://#{bucket}", "--project=#{PROJECT}"]}
  end
end

drain(jobs)

# ---------------------------------------------------------------------
# Stale sweep.
STALE_AFTER = Integer(ENV["STALE_AFTER"] || 6 * 60 * 60)
# Just above the GCP job's 110 min timeout-minutes in e2e.yml, so an
# instance this old outlived its job.
STALE_INSTANCE_AFTER = 2 * 60 * 60
SWEEP_CAP = Integer(ENV["SWEEP_CAP"] || 150)
TAG_CAP_WARN = 800
# A GitHub runner VM is named for its runner (gr), not for the VM.
UBID_NAME = /\A(?:vm|pv|nc|gr)[0-9a-z]{20,}\z/
# A postgres timeline's GCS bucket is named for the timeline ubid, and so is
# its service account once the pg-tl- names are retired.
TIMELINE_UBID = /\Apt[0-9a-z]{20,}\z/
# The VPC peering e2e names its customer network, subnet and client this way.
PEERING_E2E_PREFIX = "vpc-peering-e2e-"

require "time"

def stale?(ts, after: STALE_AFTER)
  ts && Time.new(ts) < Time.now - after
rescue ArgumentError, TypeError
  false
end

def pick_stale(items, time_key, after: STALE_AFTER)
  items.select { |i| stale?(i[time_key], after:) }.sort_by { |i| i[time_key] }.first(SWEEP_CAP)
end

# A service account carries no creation time, so age it by its oldest
# user-managed key -- minted at timeline setup, right after the bucket. An
# account still mid-setup has no user key yet, so this returns nil and the
# caller leaves it alone rather than deleting a live timeline's account.
def sa_oldest_key_time(email)
  gcloud_json("iam", "service-accounts", "keys", "list", "--iam-account=#{email}", "--managed-by=user")
    .filter_map { |k| k["validAfterTime"] }.min
end

sweep = []

pick_stale(
  gcloud_json("compute", "instances", "list", "--project=#{PROJECT}")
    .select { |i| i["name"].match?(UBID_NAME) || i["name"].start_with?(PEERING_E2E_PREFIX) }, "creationTimestamp",
  after: STALE_INSTANCE_AFTER,
).each do |i|
  zone = i["zone"].split("/").last
  sweep << {desc: "Sweeping stale instance #{i["name"]} in #{zone}",
            args: ["compute", "instances", "delete", i["name"], "--zone=#{zone}", "--project=#{PROJECT}"]}
end

pick_stale(
  gcloud_json("compute", "network-firewall-policies", "list", "--project=#{PROJECT}", "--global")
    .select { |p| p["name"].start_with?("ubicloud-") }, "creationTimestamp",
).each do |p|
  (p["associations"] || []).each do |a|
    sweep << {desc: "Sweeping stale association #{a["name"]} from #{p["name"]}",
              args: ["compute", "network-firewall-policies", "associations", "delete",
                "--firewall-policy=#{p["name"]}", "--name=#{a["name"]}",
                "--project=#{PROJECT}", "--global-firewall-policy"]}
  end
  sweep << {desc: "Sweeping stale firewall policy #{p["name"]}",
            args: ["compute", "network-firewall-policies", "delete", p["name"],
              "--project=#{PROJECT}", "--global"]}
end

all_keys = gcloud_json("resource-manager", "tags", "keys", "list", "--parent=projects/#{PROJECT}")
  .select { |k| k["shortName"].to_s.start_with?("ubicloud-") }
puts "WARN: #{all_keys.size} ubicloud tag keys in project; hard cap is 1000" if all_keys.size > TAG_CAP_WARN
pick_stale(all_keys, "createTime").each do |k|
  gcloud_json("resource-manager", "tags", "values", "list", "--parent=#{k["name"]}").each do |v|
    sweep << {desc: "Sweeping stale tag value #{v["name"]} (#{k["shortName"]})",
              args: ["resource-manager", "tags", "values", "delete", v["name"]]}
  end
  sweep << {desc: "Sweeping stale tag key #{k["name"]} (#{k["shortName"]})",
            args: ["resource-manager", "tags", "keys", "delete", k["name"]]}
end

pick_stale(
  gcloud_json("compute", "addresses", "list", "--project=#{PROJECT}")
    .select { |a| a["status"] != "IN_USE" && (a["name"].match?(UBID_NAME) || a["name"].start_with?("ubicloud-")) },
  "creationTimestamp",
).each do |a|
  region = a["region"]&.split("/")&.last
  next unless region
  sweep << {desc: "Sweeping stale address #{a["name"]} in #{region}",
            args: ["compute", "addresses", "delete", a["name"], "--region=#{region}", "--project=#{PROJECT}"]}
end

pick_stale(
  gcloud_json("compute", "networks", "subnets", "list", "--project=#{PROJECT}")
    .select { |s| s["name"].start_with?("ubicloud-", PEERING_E2E_PREFIX) }, "creationTimestamp",
).each do |s|
  region = s["region"].split("/").last
  sweep << {desc: "Sweeping stale subnet #{s["name"]} in #{region}",
            args: ["compute", "networks", "subnets", "delete", s["name"], "--region=#{region}", "--project=#{PROJECT}"]}
end

pick_stale(
  gcloud_json("compute", "networks", "list", "--project=#{PROJECT}")
    .select { |n| n["name"].start_with?("ubicloud-", PEERING_E2E_PREFIX) }, "creationTimestamp",
).each do |n|
  # The sweep drains in list order, so each peering goes before its network.
  (n["peerings"] || []).each do |p|
    sweep << {desc: "Sweeping stale peering #{p["name"]} on #{n["name"]}",
              args: ["compute", "networks", "peerings", "delete", p["name"], "--network=#{n["name"]}", "--project=#{PROJECT}"]}
  end
  sweep << {desc: "Sweeping stale VPC #{n["name"]}",
            args: ["compute", "networks", "delete", n["name"], "--project=#{PROJECT}"]}
end

# Postgres timelines leave a GCS bucket and a service account behind; the
# log-grep phase clears a live run's, but a run whose cleanup died leaks them
# and nothing above reclaims those. The bucket ages on its creation time
# directly; the account has none, so it ages on its oldest key (above), which
# also keeps a still-provisioning account -- created before its key -- safe.
pick_stale(
  gcloud_json("storage", "buckets", "list", "--project=#{PROJECT}")
    .select { |b| b["name"].to_s.match?(TIMELINE_UBID) }, "creation_time",
).each do |b|
  sweep << {desc: "Sweeping stale bucket gs://#{b["name"]}",
            args: ["storage", "rm", "-r", "gs://#{b["name"]}", "--project=#{PROJECT}"]}
end

gcloud_json("iam", "service-accounts", "list", "--project=#{PROJECT}")
  .filter_map { |s| s["email"] }
  .select { |e| e.split("@").first.match?(/\A(?:pt[0-9a-z]|pg-tl-)/) }
  .select { |e| stale?(sa_oldest_key_time(e)) }
  .first(SWEEP_CAP)
  .each do |email|
    sweep << {desc: "Sweeping stale service account #{email}",
              args: ["iam", "service-accounts", "delete", email, "--project=#{PROJECT}"]}
  end

if sweep.empty?
  puts "No stale resources to sweep"
else
  puts "Sweeping #{sweep.size} stale resources " \
    "(instances older than #{STALE_INSTANCE_AFTER / 60} min, " \
    "others older than #{STALE_AFTER / 60} min)"
  drain(sweep, passes: 1, deadline: CLEANUP_DEADLINE)
end
