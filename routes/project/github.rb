# frozen_string_literal: true

class Clover
  hash_branch(:project_prefix, "github") do |r|
    unless Config.github_app_name
      response.status = 501
      response.content_type = :text
      next "GitHub Action Runner integration is not enabled. Set GITHUB_APP_NAME to enable it."
    end

    authorize("Project:github", @project)

    r.get true do
      ds = @project.github_installations_dataset

      if api?
        paginated_result(ds, Serializers::GithubInstallation)
      else
        if (installation = ds.first) && (@project.billing_info_id || !Config.stripe_secret_key)
          r.redirect installation, "/runner"
        end
        r.redirect @project, "/github/setup"
      end
    end

    r.get web?, "create" do
      session["github_installation_project_id"] = @project.id
      r.redirect "https://github.com/apps/#{Config.github_app_name}/installations/new", 302
    end

    r.get web?, "setup" do
      @step = if @project.github_installations_dataset.empty?
        2
      elsif Config.stripe_secret_key && !@project.billing_info_id
        3
      else
        4
      end

      session["github_actions_setup_path"] = "#{@project.path}/github/setup" unless @step == 4
      view "github/setup"
    end

    r.on GITHUB_INSTALLATION_NAME_OR_UBID do |installation_name, installation_id|
      installation = if installation_name
        @project.github_installations_dataset.first(name: installation_name)
      else
        @project.github_installations_dataset.with_pk(installation_id)
      end
      check_found_object(installation)
      @installation = installation

      r.get api? do
        Serializers::GithubInstallation.serialize(installation)
      end

      r.get web?, "setting" do
        view "github/setting"
      end

      r.post web?, "set-premium" do
        enabled = typecast_params.bool("premium_runner_enabled")
        if @installation.premium_runner_enabled? != enabled
          flash["notice"] = "Premium runners #{enabled ? "enabled" : "disabled"}"
          DB.transaction do
            @installation.allocator_preferences["family_filter"] = enabled ? ["premium", "standard"] : nil
            @installation.modified!(:allocator_preferences)
            @installation.save_changes
            audit_log(@installation, enabled ? "enable_premium" : "disable_premium")
          end
        else
          no_audit_log
        end
        r.redirect @installation, "/setting"
      end

      r.post web?, "set-cache" do
        enabled = typecast_params.bool("cache_enabled")
        if @installation.cache_enabled != enabled
          flash["notice"] = "Ubicloud transparent cache #{enabled ? "enabled" : "disabled"}"
          DB.transaction do
            @installation.update(cache_enabled: enabled)
            audit_log(@installation, enabled ? "enable_cache" : "disable_cache")
          end
        else
          no_audit_log
        end
        r.redirect @installation, "/setting"
      end

      r.post web?, "set-cache-scope" do
        enabled = typecast_params.bool("cache_scope_protected")
        if @installation.cache_scope_protected != enabled
          flash["notice"] = "Cache branch protection #{enabled ? "enabled" : "disabled"}"
          DB.transaction do
            @installation.update(cache_scope_protected: enabled)
            audit_log(@installation, enabled ? "enable_cache_scope" : "disable_cache_scope")
          end
        else
          no_audit_log
        end
        r.redirect @installation, "/setting"
      end

      r.on web?, "runner" do
        r.get true do
          @runners = @installation.runners_dataset.eager(:vm, :active_workflow_run).eager_graph(:strand)
            .exclude(Sequel[:strand][:prog] => "Github::GithubRunnerNexus", Sequel[:strand][:label] => ["destroy", "wait_vm_destroy"])
            .reverse(Sequel[:github_runner][:created_at])
            .all

          @requested_vcpus = @runners.sum { Github.runner_labels[it.label]["vcpus"] }
          @allocated_vcpus = @runners.sum { it.vm&.allocated_at ? it.vm.vcpus : 0 }
          date = Date.today
          today_begin = date.to_time
          today_end = (date + 1).to_time
          last_30_day = (date - 29).to_time
          @today_usage = @installation.total_runner_amount(today_begin, today_end)
          @last_30_usage = @installation.total_runner_amount(last_30_day, today_end)

          view "github/runner"
        end

        r.delete :ubid_uuid do |id|
          next unless (runner = @installation.runners_dataset.with_pk(id))

          DB.transaction do
            runner.incr_skip_deregistration
            runner.incr_destroy
            audit_log(runner, "destroy")
          end
          flash["notice"] = "Runner '#{runner.ubid}' forcibly terminated"
          r.redirect @project, "/github/#{@installation.ubid}/runner"
        end

        r.on @project.get_ff_github_runner_metrics, :ubid_uuid do |id|
          @runner = @installation.runners_dataset.with_pk(id)
          check_found_object(@runner)

          r.get "metrics", r.accepts_json? do
            metrics_response(Metrics::GITHUB_RUNNER_METRICS, @runner.ubid, GithubRunner.victoria_metrics_client)
          end

          r.get true do
            view "github/runner_metrics"
          end
        end
      end

      r.get web?, "cache" do
        @entries_by_repo = @installation
          .cache_entries_dataset
          .exclude(committed_at: nil)
          .eager(repository: :installation)
          .reverse(:created_at)
          .all
          .group_by(&:repository)

        view "github/cache"
      end

      r.delete web?, "cache" do
        ubids = typecast_params.array(:ubid_uuid, "ubids") || []
        flash["notice"] = DB.transaction do
          entries = @installation.cache_entries_dataset.where(Sequel[:github_cache_entry][:id] => ubids).for_update.all

          if entries.empty?
            no_audit_log
            "No cache entries selected for deletion"
          else
            num_entries = entries.size
            DB.ignore_duplicate_queries do
              entries.group_by(&:repository_id).each do |repository_id, entries|
                Prog::Github::DeleteCacheEntries.assemble(repository_id, cache_entry_ids: entries.map(&:id))
              end
            end
            entry = entries.shift
            audit_log(entry, "destroy", entries)
            "#{num_entries} cache entr#{(num_entries == 1) ? "y" : "ies"} scheduled for deletion"
          end
        end

        r.redirect @installation, "/cache"
      end

      r.get web?, "runs" do
        load_github_repository_filter
        limit = 25
        run_id, run_attempt = typecast_params.pos_int(%w[run_id run_attempt].freeze)
        at = typecast_params.time("at")
        today = Time.now.utc.to_date
        oldest_date = today - 42

        # All repositories use the installation indexes on created_at and
        # completed_at, so completed runs without completed_at are left out.
        active_ds, completed_ds, active_key, completed_key = if (repository = @repository)
          [repository.active_workflow_runs_dataset, repository.completed_workflow_runs_dataset, %i[run_id run_attempt], %i[create_date run_id run_attempt]]
        else
          [
            installation.active_workflow_runs_dataset.reverse(:created_at, :run_id, :run_attempt),
            installation.completed_workflow_runs_dataset.exclude(completed_at: nil).reverse(:completed_at, :run_id, :run_attempt),
            %i[created_at run_id run_attempt],
            %i[completed_at run_id run_attempt],
          ]
        end

        cursor = [run_id, run_attempt] if run_id && run_attempt && (repository || at)

        @runs = if (date = typecast_params.date("date"))
          date = date.clamp(oldest_date, today)
          []
        else
          date = today
          ds = active_ds.limit(limit + 1)
          if cursor
            ds = ds.where(Sequel[active_key] <= (repository ? cursor : [at, *cursor]))
            cursor = nil
          end
          ds.all
        end

        num_active_runs = @runs.length
        if num_active_runs <= limit
          earliest_search_date = [date - 6, oldest_date].max
          ds = completed_ds
            .where(create_date: earliest_search_date..date)
            .limit(limit + 1 - num_active_runs)
          ds = ds.where(Sequel[completed_key] <= [repository ? date : at, *cursor]) if cursor
          @runs.concat(ds.all)
        end

        older_runs_params = if @runs.length > limit
          next_run = @runs.pop
          params = {"run_id" => next_run.run_id, "run_attempt" => next_run.run_attempt}
          if repository
            params["date"] = next_run.create_date if next_run.completed?
          else
            params["date"] = date if next_run.completed?
            params["at"] = (next_run.completed? ? next_run.completed_at : next_run.created_at).utc.iso8601(6)
          end
          params
        elsif earliest_search_date > oldest_date
          {"date" => date - 7}
        end
        @older_runs_params = (repository && older_runs_params) ? {"repository" => repository.ubid}.merge(older_runs_params) : older_runs_params

        @empty_date_range = [earliest_search_date, date] if @runs.empty?
        @repository_names = installation.repositories_dataset.where(id: @runs.map(&:repository_id).uniq).select_hash(:id, :name) unless repository

        view "github/runs"
      end

      r.get web?, "analytics" do
        load_github_repository_filter
        today = Time.now.utc.to_date
        @metrics = (@repository || installation).completed_workflow_jobs_dataset
          .where(workflow_run_create_date: (today - 6)..today)
          .reverse(:completed_at)
          .limit(1000)
          .from_self
          .select_group(*(:repository_id unless @repository), :workflow_name)
          .select_append {
            [
              it.count.function.*.as(:count),
              it.count.function.*.filter(conclusion: "success").as(:success_count),
              it.sum(:duration).as(:total),
              it.max(:duration).as(:max),
              it.percentile_disc(0.5).within_group(:duration).as(:p50),
              it.percentile_disc(0.9).within_group(:duration).as(:p90),
              it.percentile_disc(0.99).within_group(:duration).as(:p99),
            ]
          }
          .order(Sequel.desc(:total), :workflow_name)
          .all
        @repository_names = installation.repositories_dataset.where(id: @metrics.map { it[:repository_id] }.uniq).select_hash(:id, :name) unless @repository

        view "github/analytics"
      end

      r.on "repository" do
        r.get api? do
          paginated_result(installation.repositories_dataset.with_runners.order(:name), Serializers::GithubRepository, installation:)
        end

        r.get web? do
          @repositories = installation.repositories_dataset.with_runners.order(:name).all
          view "github/repositories"
        end

        r.on GITHUB_REPOSITORY_NAME_OR_UBID do |repository_name, repository_id|
          repository = if repository_name
            installation.repositories_dataset.first(name: "#{installation.name}/#{repository_name}")
          else
            installation.repositories_dataset.with_pk(repository_id)
          end
          check_found_object(repository)
          @repository = repository

          r.get api? do
            Serializers::GithubRepository.serialize(repository, installation:)
          end

          r.get web?, "job-metrics" do
            r.redirect installation, "/analytics?repository=#{repository.ubid}"
          end

          r.get web?, "runs" do
            r.redirect installation, "/runs?repository=#{repository.ubid}"
          end

          r.on web?, "run", Date, Integer, Integer do |date, run_id, run_attempt|
            cond = {create_date: date, run_id:, run_attempt:}
            next unless (@run = repository.active_workflow_runs_dataset.first(cond) ||
              repository.completed_workflow_runs_dataset.first(cond))

            r.get true do
              @jobs = @run.completed_workflow_jobs
              @jobs = @run.active_runners + @jobs unless @run.completed?

              view "github/run"
            end

            r.on Integer do |job_id|
              @job = @run.completed_workflow_jobs_dataset.first(job_id:)
              @job ||= @run.active_runners_dataset.first(job_id:) unless @run.completed?
              next unless @job

              r.get true do
                @page = "overview"
                view "github/job"
              end

              r.on @project.get_ff_github_runner_metrics do
                r.get "charts" do
                  @page = "charts"
                  view "github/job"
                end

                r.get "metrics", r.accepts_json? do
                  runner_ubid = @job.completed? ? UBID.to_ubid(@job.runner_id) : @job.ubid
                  metrics_response(Metrics::GITHUB_RUNNER_METRICS, runner_ubid, GithubRunner.victoria_metrics_client)
                end
              end
            end
          end

          r.on "cache" do
            r.get api? do
              paginated_result(repository.cache_entries_dataset.exclude(committed_at: nil).order(:id), Serializers::GithubCacheEntry, installation:, repository:)
            end

            r.delete true do
              if repository.cache_entries_dataset.empty?
                no_audit_log
                notice = "No existing cache entries to delete"
              else
                DB.transaction do
                  Prog::Github::DeleteCacheEntries.assemble(repository.id)
                  audit_log(repository, "delete_all_cache_entries")
                end
                notice = "Scheduled deletion of existing cache entries"
              end

              if web?
                flash["notice"] = notice
                r.redirect @project, "/github/#{@installation.ubid}/cache"
              else
                204
              end
            end

            r.is api?, :ubid_uuid do |id|
              entry = repository.cache_entries_dataset.with_pk(id)
              check_found_object(entry)

              r.get do
                Serializers::GithubCacheEntry.serialize(entry, installation:, repository:)
              end

              r.delete do
                begin
                  entry.delete_blob_storage
                rescue Aws::S3::Errors::InternalError
                  raise CloverError.new(500, "InternalError", "Internal error when destroying cache entry")
                end

                DB.transaction do
                  entry.require_modification = false
                  entry.destroy
                  audit_log(entry, "destroy")
                end

                204
              end
            end
          end
        end
      end
    end
  end
end
