# frozen_string_literal: true

class PostgresServer < Sequel::Model
  module Gcp
    # Firewall policy reconciliation on a dedicated VPC can keep a server
    # unreachable past the default threshold, so wait twice as long.
    DEDICATED_VPC_OPEN_SESSION_FAILURE_PAGE_THRESHOLD = 10 * 60

    # Raised for the archiving daemon only; backup-push reads wal-g.env alone.
    WALG_DAEMON_UPLOAD_CONCURRENCY = 8
    # wal-g buffers a chunk per GCS upload; its default 50 MiB would put eight
    # uploads past the daemon's GOMEMLIMIT.
    WALG_DAEMON_GCS_CHUNK_SIZE = 16 * 1024 * 1024

    private

    def gcp_add_provider_configs(configs)
      # No GCP-specific Postgres configs needed initially
      nil
    end

    # Via the vm, not the resource: the resource row is deleted before its
    # servers finish destroying, and they stay monitored until then.
    def gcp_open_session_failure_page_threshold
      private_subnet = vm.user_nic.private_subnet
      if private_subnet.gcp_vpc&.dedicated_for_subnet_id == private_subnet.id
        DEDICATED_VPC_OPEN_SESSION_FAILURE_PAGE_THRESHOLD
      else
        MonitorableResource::OPEN_SESSION_FAILURE_PAGE_THRESHOLD
      end
    end

    def gcp_refresh_walg_blob_storage_credentials
      # Write the per-timeline SA key JSON so WAL-G can use
      # GOOGLE_APPLICATION_CREDENTIALS to access GCS.
      return unless timeline.access_key

      vm.sshable.write_file("/etc/postgresql/gcs-sa-key.json", timeline.secret_key, user: "postgres")
    end

    # systemd reads this drop-in's EnvironmentFile after the unit's wal-g.env,
    # and when both set a variable, the later file wins.
    def gcp_write_walg_daemon_env
      concurrency = WALG_DAEMON_UPLOAD_CONCURRENCY
      vm.sshable.write_file("/etc/postgresql/wal-g-daemon.env", "WALG_UPLOAD_CONCURRENCY=#{concurrency}\nGCS_MAX_CHUNK_SIZE=#{WALG_DAEMON_GCS_CHUNK_SIZE}\n")
      vm.sshable.write_file("/etc/systemd/system/wal-g.service.d/daemon-env.conf", "[Service]\nEnvironmentFile=/etc/postgresql/wal-g-daemon.env\n")
    end

    def gcp_storage_device_paths
      # Ask the guest which local SSDs exist rather than deriving them from
      # VmStorageVolume rows, which do not map one to one onto disks. Sort
      # numerically so md0 members follow device numbering; a glob alone would
      # order ssd-10 before ssd-2.
      vm.sshable.cmd("ls /dev/disk/by-id/google-local-nvme-ssd-*")
        .split.sort_by! { it[/\d+\z/].to_i }
    end

    def gcp_attach_s3_policy_if_needed
      if Config.gcp_postgres_iam_access && (vm_sa_email = vm.vm_gcp_resource.service_account_email)
        credential = resource.location.location_credential_gcp
        member = "serviceAccount:#{vm_sa_email}"

        # switch_to_new_timeline can reach this before the timeline strand
        # ran setup_bucket, so ensure the bucket exists first.
        timeline.create_bucket

        bucket = credential.storage_client.bucket(timeline.ubid)
        policy = bucket.policy requested_policy_version: 3
        # Condition-scoped bindings are skipped: joining one would grant less
        # than the whole bucket.
        if (role_binding = policy.bindings.find { it.role == "roles/storage.objectAdmin" && it.condition.nil? })
          return if role_binding.members.include?(member)
          role_binding.members << member
        else
          policy.bindings.insert(role: "roles/storage.objectAdmin", members: [member])
        end
        bucket.policy = policy
        return
      end

      return if timeline.access_key # service account already exists for this timeline

      credential = resource.location.location_credential_gcp
      # Name the account for the timeline ubid, like its bucket. The ubid is 26
      # chars, within GCP's 30-char account id limit, so no truncation and no
      # prefix -- which also keeps two timelines sharing a ubid prefix from
      # colliding on one account.
      service_account_name = timeline.ubid
      service_account_email = "#{service_account_name}@#{credential.project_id}.iam.gserviceaccount.com"
      begin
        service_account = credential.iam_client.get_project_service_account("projects/#{credential.project_id}/serviceAccounts/#{service_account_email}")
      rescue Google::Apis::ClientError => e
        raise unless e.status_code == 404
        service_account = credential.iam_client.create_service_account(
          "projects/#{credential.project_id}",
          Google::Apis::IamV1::CreateServiceAccountRequest.new(
            account_id: service_account_name,
            service_account: Google::Apis::IamV1::ServiceAccount.new(
              display_name: "Postgres timeline #{timeline.ubid}",
              description: "Ubicloud postgres timeline service account [Ubicloud=#{Config.provider_resource_tag_value}]",
            ),
          ),
        )
      end
      # Emit on both branches: a partial-restart caller that re-enters
      # this method and finds the SA already present must still surface
      # the email so e2e cleanup can grep it out of foreman.log.
      Clog.emit("GCP service account created",
        {gcp_service_account_created: service_account.email})

      # Grant the parent service account permission to create keys for this
      # child service account. The parent may lack project-level
      # iam.serviceAccountKeys.create, so we grant it at the service account
      # resource level instead. Read-modify-write to preserve any existing
      # bindings (e.g. on retry).
      target_role = "roles/iam.serviceAccountKeyAdmin"
      target_member = "serviceAccount:#{credential.service_account_email}"
      existing_policy = credential.iam_client.get_project_service_account_iam_policy(service_account.name)
      bindings = existing_policy.bindings || []
      role_binding = bindings.find { it.role == target_role }
      if role_binding
        role_binding.members << target_member unless role_binding.members.include?(target_member)
      else
        bindings << Google::Apis::IamV1::Binding.new(role: target_role, members: [target_member])
      end
      existing_policy.bindings = bindings
      credential.iam_client.set_service_account_iam_policy(
        service_account.name,
        Google::Apis::IamV1::SetIamPolicyRequest.new(policy: existing_policy),
      )

      # Ensure the GCS bucket exists before setting IAM policy on it.
      # The timeline nexus creates the bucket asynchronously, but during
      # failover/promotion switch_to_new_timeline calls increment_s3_new_timeline
      # before the timeline strand has had a chance to run setup_bucket.
      timeline.create_bucket

      bucket = credential.storage_client.bucket(timeline.ubid)
      policy = bucket.policy requested_policy_version: 3
      policy.bindings.insert(
        role: "roles/storage.objectAdmin",
        members: ["serviceAccount:#{service_account.email}"],
      )
      bucket.policy = policy

      key = credential.iam_client.create_service_account_key(service_account.name)
      # The google-apis gem auto-decodes base64 fields from the API response,
      # so private_key_data is already raw JSON bytes.
      key_json = key.private_key_data.force_encoding("UTF-8")

      timeline.update(access_key: service_account.email, secret_key: key_json)
    end

    # Must run while the service account exists: once it is deleted GCP rewrites
    # its policy member to a `deleted:...?uid=` string this can no longer match,
    # and keeps it for up to 60 days. #destroy retries if an error is raised.
    # The timeline to detach is passed in because it is not always
    # timeline.parent: the version upgrade switches with parent_id nil.
    def gcp_detach_s3_policy(detached_timeline)
      return unless (vm_sa_email = vm.vm_gcp_resource&.service_account_email)

      credential = detached_timeline.location.location_credential_gcp
      return unless (bucket = credential.storage_client.bucket(detached_timeline.ubid))

      member = "serviceAccount:#{vm_sa_email}"
      policy = bucket.policy requested_policy_version: 3
      emptied = []
      changed = false
      policy.bindings.each do |role_binding|
        next unless role_binding.role == "roles/storage.objectAdmin"
        next unless role_binding.members.delete(member)
        # A binding cannot carry an empty members list, so it goes with its
        # last member. Collected because bindings cannot be removed mid-loop.
        emptied << role_binding if role_binding.members.empty?
        changed = true
      end
      emptied.each { policy.bindings.remove(it) }
      bucket.policy = policy if changed
    end

    def gcp_increment_s3_new_timeline
      incr_configure_s3_new_timeline
    end
  end
end
