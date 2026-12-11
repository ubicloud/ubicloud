# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Prog::Postgres::ScanResourceCtype do
  subject(:nx) { described_class.new(st) }

  let(:project) { Project.create(name: "test-project") }
  let(:postgres_resource) { create_postgres_resource(project:, location_id: Location::HETZNER_FSN1_ID) }
  let(:st) { described_class.assemble(postgres_resource.id) }
  let(:unit) { "ctype_scan_#{st.ubid}_0" }
  let(:target) { {"action" => "scan", "relation" => "users", "objects" => ["citext: users_email_key"], "size_bytes" => 200 * 2**20, "query" => counts_query("email::text ~ '[^\\x01-\\x7f]'", "users")} }
  let(:empty_result) { described_class::EMPTY_RESULT }

  # Returns the sshable of the server the prog reads, loaded through the
  # prog's own resource object so the stub applies.
  def prime_sshable
    create_postgres_server(resource: postgres_resource)
    nx.server.vm.sshable
  end

  def counts_query(filter, relation)
    "SELECT 'ctype_scan_counts' AS marker, count(*) FILTER (WHERE #{filter}) AS nonascii, count(*) AS total FROM #{relation}"
  end

  def psql_cmd(dbname_arg)
    "PGOPTIONS='-c statement_timeout=60s' psql -U postgres -d #{dbname_arg} -t --csv -v 'ON_ERROR_STOP=1'"
  end

  describe ".assemble" do
    it "creates a strand for the resource" do
      expect(st.prog).to eq("Postgres::ScanResourceCtype")
      expect(st.label).to eq("start")
      expect(st.stack[0]["subject_id"]).to eq(postgres_resource.id)
      expect(st.stack[0]["max_table_gib"]).to eq(10)
      expect(st.stack[0]["min_table_mib"]).to eq(100)
    end

    it "takes no size limits for a scan on a fork" do
      stack = described_class.assemble(postgres_resource.id, max_table_gib: nil, min_table_mib: nil).stack[0]
      expect(stack["max_table_gib"]).to be_nil
      expect(stack["min_table_mib"]).to be_nil
    end
  end

  describe "#before_run" do
    it "pops if the resource is gone" do
      postgres_resource.destroy
      expect { nx.before_run }.to exit({"msg" => "postgres resource is gone"})
    end

    it "pops if the resource is being destroyed" do
      postgres_resource.incr_destroying
      expect { nx.before_run }.to exit({"msg" => "postgres resource is gone"})
    end

    it "does nothing while the resource is alive" do
      expect(nx.before_run).to be_nil
    end
  end

  describe "#start" do
    it "registers a non-paging deadline, then hops" do
      expect { nx.start }.to hop("list_databases")
      expect(nx.strand.stack[0]["deadline_page"]).to be false
      expect(Time.new(nx.strand.stack[0]["deadline_at"])).to be_within(5).of(Time.now + 24 * 60 * 60)
    end
  end

  describe "#server" do
    it "skips a resource with no representative server" do
      expect { nx.server }.to exit({"msg" => "skipped", "reason" => "no representative server"})
    end

    it "reads a standby when there is one" do
      create_postgres_server(resource: postgres_resource)
      standby = create_postgres_server(resource: postgres_resource, is_representative: false)
      expect(nx.server.id).to eq(standby.id)
    end

    it "reads the primary when the only standby is still catching up" do
      primary = create_postgres_server(resource: postgres_resource)
      create_postgres_server(resource: postgres_resource, is_representative: false).update(synchronization_status: "catching_up")
      expect(nx.server.id).to eq(primary.id)
    end

    it "reads the representative server when there is no standby" do
      primary = create_postgres_server(resource: postgres_resource)
      expect(nx.server.id).to eq(primary.id)
    end
  end

  describe "#list_databases" do
    it "keeps the databases in the frame" do
      sshable = prime_sshable
      expect(sshable).to receive(:_cmd).with(psql_cmd("postgres"), stdin: described_class::DATABASES_SQL).and_return("app\npostgres\n")
      expect { nx.list_databases }.to hop("list_targets")
      expect(frame_value(nx, "databases")).to eq(["app", "postgres"])
      expect(frame_value(nx, "results")).to eq({})
      expect(frame_value(nx, "step")).to eq(0)
    end

    it "pops unreachable when no database is returned" do
      sshable = prime_sshable
      expect(sshable).to receive(:_cmd).with(psql_cmd("postgres"), stdin: described_class::DATABASES_SQL).and_return("")
      expect { nx.list_databases }.to exit({"msg" => "unreachable", "error" => "no databases returned"})
    end

    it "pops unreachable when it cannot list the databases" do
      sshable = prime_sshable
      expect(sshable).to receive(:_cmd).with(psql_cmd("postgres"), stdin: described_class::DATABASES_SQL).and_raise(Sshable::SshError.new("boom", "", "connection refused", nil, nil))
      expect { nx.list_databases }.to exit({"msg" => "unreachable", "error" => "connection refused"})
    end
  end

  describe "#list_targets" do
    before { refresh_frame(nx, new_values: {"databases" => ["app"], "results" => {}, "step" => 0}) }

    let(:large_query) { counts_query("body::text ~ '[^\\x01-\\x7f]'", "events") }
    let(:tags_query) { counts_query("name::text ~ '[^\\x01-\\x7f]'", "tags") }
    let(:notes_query) { counts_query("body::text ~ '[^\\x01-\\x7f]'", "notes") }
    let(:notes) { {"action" => "scan", "relation" => "notes", "objects" => ["check_constraint: notes.body_check"], "size_bytes" => 8192, "query" => notes_query} }

    def stub_targets(sshable)
      expect(sshable).to receive(:_cmd).with(psql_cmd("dbname\\=\\'app\\'"), stdin: described_class::TARGETS_SQL).and_return(<<~CSV)
        refresh,mv,"[{""kind"": ""materialized_view"", ""object"": ""mv""}]",,
        reindex,users_name_idx,"[{""kind"": ""sort_order"", ""object"": ""users_name_idx""}]",,
        scan,events,"[{""kind"": ""pg_trgm"", ""object"": ""events_body_trgm""}]",#{11 * 2**30},"#{large_query}"
        scan,tags,"[{""kind"": ""citext"", ""object"": ""tags_name_key""}, {""kind"": ""expression"", ""object"": ""tags_lower_name""}]",8192,"#{tags_query}"
        scan,notes,"[{""kind"": ""check_constraint"", ""object"": ""notes.body_check""}]",8192,"#{notes_query}"
        scan,users,"[{""kind"": ""citext"", ""object"": ""users_email_key""}]",#{200 * 2**20},"#{target["query"]}"
        unresolved,parted,"[{""kind"": ""partition_key"", ""object"": ""parted""}]",,
      CSV
    end

    it "keeps the tables to scan, and records the objects that need no scan, the tables over the size limit, and the indexes of small tables" do
      stub_targets(prime_sshable)
      expect { nx.list_targets }.to hop("wait_table_scan")
      expect(frame_value(nx, "targets")).to eq([notes, target])
      expect(frame_value(nx, "results")).to eq({"app" => empty_result.merge("refresh" => ["materialized_view: mv"], "unresolved" => ["partition_key: parted"],
        "reindex" => ["sort_order: users_name_idx", "citext: tags_name_key", "expression: tags_lower_name"],
        "large" => [{"relation" => "events", "objects" => ["pg_trgm: events_body_trgm"], "size_bytes" => 11 * 2**30}])})
    end

    it "scans every table when there are no size limits" do
      refresh_frame(nx, new_values: {"max_table_gib" => nil, "min_table_mib" => nil})
      stub_targets(prime_sshable)
      expect { nx.list_targets }.to hop("wait_table_scan")
      expect(frame_value(nx, "targets").map { it["relation"] }).to eq(["events", "tags", "notes", "users"])
      expect(frame_value(nx, "results")["app"]["large"]).to eq([])
      expect(frame_value(nx, "results")["app"]["reindex"]).to eq(["sort_order: users_name_idx"])
    end

    it "records a failed database and scans nothing in it" do
      sshable = prime_sshable
      expect(sshable).to receive(:_cmd).with(psql_cmd("dbname\\=\\'app\\'"), stdin: described_class::TARGETS_SQL).and_raise(Sshable::SshError.new("boom", "", "canceling statement", nil, nil))
      expect { nx.list_targets }.to hop("wait_table_scan")
      expect(frame_value(nx, "targets")).to eq([])
      expect(frame_value(nx, "results")).to eq({"app" => empty_result.merge("failed" => [{"error" => "canceling statement"}])})
    end
  end

  describe "#wait_table_scan" do
    def prime(targets:, databases: ["app"])
      refresh_frame(nx, new_values: {"databases" => databases, "results" => {"app" => empty_result}, "targets" => targets, "step" => 0})
      prime_sshable
    end

    def expect_cleanup(sshable)
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 clean #{unit}")
    end

    # The journal tail of a finished scan: the systemd line names the query,
    # and psql prints the counts.
    def scan_log(counts)
      <<~LOG
        Oct 21 10:00:00 host systemd[1]: Started #{unit}.service - /bin/bash -c "sudo -u postgres psql -c #{target["query"]}".
        #{"Oct 21 10:00:02 host bash[1234]: ctype_scan_counts,#{counts}\n" if counts}
      LOG
    end

    def expect_log(sshable, log)
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check #{unit}").and_return("Succeeded")
      expect(sshable).to receive(:_cmd).with("sudo journalctl -u #{unit} -n 20 --no-pager").and_return(log)
    end

    it "hops to report after the last table of the last database" do
      prime(targets: [])
      expect { nx.wait_table_scan }.to hop("report")
    end

    it "hops to the next database after its last table" do
      prime(targets: [], databases: ["app", "postgres"])
      expect { nx.wait_table_scan }.to hop("list_targets")
    end

    it "starts the scan of the next table" do
      sshable = prime(targets: [target])
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check #{unit}").and_return("NotStarted")
      command = ["sudo", "-u", "postgres", "psql", "-U", "postgres", "-X", "-d", "dbname='app'", "-t", "--csv", "-v", "ON_ERROR_STOP=1", "-c", target["query"]]
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 run #{unit} #{command.shelljoin}", stdin: nil, log: :on_error_or_slow)
      expect { nx.wait_table_scan }.to nap(5)
    end

    it "naps while the scan runs" do
      sshable = prime(targets: [target])
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check #{unit}").and_return("InProgress")
      expect { nx.wait_table_scan }.to nap(5)
      expect(frame_value(nx, "step")).to eq(0)
    end

    it "counts a table with only ASCII rows as safe, then moves to the next table" do
      sshable = prime(targets: [target, target])
      expect_log(sshable, scan_log("0,12"))
      expect_cleanup(sshable)
      expect { nx.wait_table_scan }.to nap(5)
      expect(frame_value(nx, "results")).to eq({"app" => empty_result.merge("safe" => 1)})
      expect(frame_value(nx, "targets")).to eq([target])
      expect(frame_value(nx, "step")).to eq(1)
    end

    it "lists a table with non-ASCII rows for a rebuild" do
      sshable = prime(targets: [target])
      expect_log(sshable, scan_log("3,12"))
      expect_cleanup(sshable)
      expect { nx.wait_table_scan }.to nap(5)
      expect(frame_value(nx, "results")).to eq({"app" => empty_result.merge("rebuild" => [{"relation" => "users", "objects" => ["citext: users_email_key"], "size_bytes" => 200 * 2**20, "nonascii" => 3, "total" => 12}])})
    end

    it "reads the log again while journald has not received the counts" do
      sshable = prime(targets: [target])
      expect_log(sshable, scan_log(nil))
      expect { nx.wait_table_scan }.to nap(5)
      expect(frame_value(nx, "log_reads")).to eq(1)
      expect(frame_value(nx, "step")).to eq(0)
    end

    it "lists the scan as failed when the counts never reach the log" do
      sshable = prime(targets: [target])
      refresh_frame(nx, new_values: {"log_reads" => described_class::LOG_READ_LIMIT - 1})
      expect_log(sshable, scan_log(nil))
      expect_cleanup(sshable)
      expect { nx.wait_table_scan }.to nap(5)
      expect(frame_value(nx, "results")["app"]["failed"]).to eq([{"relation" => "users", "objects" => ["citext: users_email_key"], "error" => ["no counts in the log"] + scan_log(nil).lines.map(&:chomp)}])
      expect(frame_value(nx, "log_reads")).to eq(0)
      expect(frame_value(nx, "step")).to eq(1)
    end

    it "lists a failed scan with the end of its log" do
      sshable = prime(targets: [target])
      expect(sshable).to receive(:_cmd).with("common/bin/daemonizer2 check #{unit}").and_return("Failed")
      expect(sshable).to receive(:_cmd).with("sudo journalctl -u #{unit} -n 20 --no-pager").and_return("ERROR: canceling statement due to conflict with recovery\n")
      expect_cleanup(sshable)
      expect { nx.wait_table_scan }.to nap(5)
      expect(frame_value(nx, "results")).to eq({"app" => empty_result.merge("failed" => [{"relation" => "users", "objects" => ["citext: users_email_key"], "error" => ["ERROR: canceling statement due to conflict with recovery"]}])})
    end
  end

  describe "#report" do
    def report_with(results)
      refresh_frame(nx, new_values: {"results" => results})
      nx.report
    end

    def job(*sqls)
      sqls + [described_class::REFRESH_VERSIONS_SQL]
    end

    # The reindex script for the given jobs.
    def script(jobs)
      <<~RUBY
        pg = udec("#{postgres_resource.ubid}")
        sshable = pg.representative_server.vm.sshable
        jobs = {
        #{jobs.map { |database, sqls| "  #{database.inspect} => [#{sqls.map(&:inspect).join(", ")}]," }.join("\n")}
        }
        jobs.each_with_index do |(db, sqls), i|
          sshable.d_run("ctype_reindex_\#{i}", "sudo", "-u", "postgres", "psql", "-U", "postgres", "-X",
            "-d", PostgresServer.conninfo(db), "-v", "ON_ERROR_STOP=1", *sqls.flat_map { ["-c", it] })
        end
      RUBY
    end

    # A verdict without jobs is one that must not be acted on.
    def verdict(msg, results, jobs = nil, by_hand: [], **databases)
      verdict = {"msg" => msg, "rebuild_databases" => [], "reindex_databases" => [], "large_databases" => [], "failed_databases" => [], "refresh_databases" => [],
                 "unresolved_databases" => [], **databases.transform_keys { "#{it}_databases" }, "databases" => results, "by_hand" => by_hand}
      jobs ? verdict.merge("reindex_jobs" => jobs, "reindex_script" => script(jobs)) : verdict
    end

    let(:users) { {"relation" => "users", "objects" => ["citext: users_email_key"]} }

    it "pops clean, with jobs that refresh the materialized views and the versions, when every table is safe" do
      results = {"app" => empty_result.merge("safe" => 2, "refresh" => ["materialized_view: mv"]), "postgres" => empty_result}
      expect { report_with(results) }.to exit(verdict("clean", results, {"app" => job("REFRESH MATERIALIZED VIEW mv"), "postgres" => job}, refresh: ["app"]))
    end

    it "pops rebuild with jobs that reindex each index once per database" do
      results = {
        "app" => empty_result.merge("rebuild" => [
          {"relation" => "users", "objects" => ["citext: users_email_key", "pg_trgm: users_name_trgm"]},
          {"relation" => "posts", "objects" => ["expression: posts_lower_idx"]},
        ]),
        "postgres" => empty_result,
        "shop" => empty_result.merge("rebuild" => [{"relation" => "items", "objects" => ["pg_trgm: items_name_trgm", "pg_trgm: items_name_trgm"]}]),
      }
      jobs = {
        "app" => job("REINDEX INDEX users_email_key", "REINDEX INDEX users_name_trgm", "REINDEX INDEX posts_lower_idx"),
        "postgres" => job,
        "shop" => job("REINDEX INDEX items_name_trgm"),
      }
      expect { report_with(results) }.to exit(verdict("rebuild", results, jobs, rebuild: ["app", "shop"]))
    end

    it "pops rebuild for objects on ICU rules, and reindexes their indexes before refreshing the materialized views" do
      results = {"app" => empty_result.merge("reindex" => ["sort_order: users_name_idx", "expression: users_name_idx"], "refresh" => ["materialized_view: mv"])}
      jobs = {"app" => job("REINDEX INDEX users_name_idx", "REFRESH MATERIALIZED VIEW mv")}
      expect { report_with(results) }.to exit(verdict("rebuild", results, jobs, reindex: ["app"], refresh: ["app"]))
    end

    it "pops review, without jobs, when an object to rebuild is not an index" do
      results = {"app" => empty_result.merge("rebuild" => [{"relation" => "posts", "objects" => ["expression: posts_lower_idx", "stored_column: posts.body_tsv"]}]),
                 "shop" => empty_result.merge("reindex" => ["check_constraint: items.name_check"])}
      expect { report_with(results) }.to exit(verdict("review", results, by_hand: ["app: stored_column: posts.body_tsv", "shop: check_constraint: items.name_check"],
        rebuild: ["app"], reindex: ["shop"]))
    end

    it "reads the results of a scan that started before a result key was added" do
      results = {"app" => empty_result.except("reindex").merge("safe" => 1)}
      expect { report_with(results) }.to exit(verdict("clean", {"app" => empty_result.merge("safe" => 1)}, {"app" => job}))
    end

    it "puts customer names into the script only as Ruby string literals" do
      database = %(it's "\#{x})
      index = %("Odd ""i\#{dx}"")
      results = {database => empty_result.merge("rebuild" => [{"relation" => "t", "objects" => ["pg_trgm: #{index}"]}])}
      verdict = catch(:prog_return) { report_with(results) }.exitval
      script = verdict["reindex_script"]
      expect { RubyVM::InstructionSequence.compile(script) }.not_to raise_error
      jobs = eval(script[/^jobs = \{.*?^\}$/m].delete_prefix("jobs = "))  # rubocop:disable Security/Eval
      expect(jobs).to eq(database => job("REINDEX INDEX #{index}"))
      expect(verdict["reindex_jobs"]).to eq(jobs)
    end

    it "pops fork_scan, without jobs, when a table is over the size limit, before rebuild" do
      results = {"app" => empty_result.merge("rebuild" => [users]), "postgres" => empty_result.merge("large" => [{"relation" => "events"}])}
      expect { report_with(results) }.to exit(verdict("fork_scan", results, rebuild: ["app"], large: ["postgres"]))
    end

    it "pops review, without jobs, when a scan failed or an object is unresolved, before rebuild" do
      results = {"app" => empty_result.merge("rebuild" => [users], "unresolved" => ["partition_key: parted"]), "postgres" => empty_result.merge("failed" => [{"error" => "boom"}])}
      expect { report_with(results) }.to exit(verdict("review", results, rebuild: ["app"], failed: ["postgres"], unresolved: ["app"]))
    end
  end

  # Runs TARGETS_SQL in the test database, as psql runs it in a customer
  # database, and keeps the rows for the fixtures. Their columns use a libc
  # C.UTF-8 collation, so their case rules come from glibc whatever the test
  # database's own locale is. A plain tsvector column has no collation and
  # follows the database ctype, so its spec needs one that is not C or POSIX.
  describe "TARGETS_SQL" do
    before { DB.run("CREATE COLLATION scan_c_utf8 (provider = libc, locale = 'C.UTF-8')") }

    def targets
      DB.fetch(described_class::TARGETS_SQL).all.select { it[:relation].include?("scan_") }
    end

    it "resolves each kind of object to the columns it reads, and refreshes the materialized views that read others after them" do
      DB.run(<<~SQL)
        CREATE TABLE scan_t (id int PRIMARY KEY, name text COLLATE scan_c_utf8, body text COLLATE scan_c_utf8, code citext COLLATE scan_c_utf8 UNIQUE,
          unread text COLLATE scan_c_utf8, low text COLLATE scan_c_utf8 GENERATED ALWAYS AS (lower(name)) STORED, CHECK (upper(body) <> 'X'));
        CREATE INDEX scan_pred ON scan_t (id) WHERE name ILIKE 'a%';
        CREATE TABLE scan_part (region text COLLATE scan_c_utf8, other text COLLATE scan_c_utf8) PARTITION BY LIST (lower(region));
        CREATE MATERIALIZED VIEW scan_mv AS SELECT lower(name) AS l FROM scan_t;
        CREATE MATERIALIZED VIEW scan_a_mv AS SELECT upper(l) AS u FROM scan_mv;
        CREATE VIEW scan_v AS SELECT l FROM scan_mv;
        CREATE MATERIALIZED VIEW scan_b_mv AS SELECT l FROM scan_v;
      SQL
      expect(targets.map { it.values_at(:action, :relation, :objects) }).to eq([
        ["refresh", "scan_mv", %([{"kind": "materialized_view", "object": "scan_mv"}])],
        ["refresh", "scan_a_mv", %([{"kind": "materialized_view", "object": "scan_a_mv"}])],
        ["refresh", "scan_b_mv", %([{"kind": "materialized_view", "object": "scan_b_mv"}])],
        ["scan", "scan_part", %([{"kind": "partition_key", "object": "scan_part"}])],
        ["scan", "scan_t", %([{"kind": "check_constraint", "object": "scan_t.scan_t_body_check"}, {"kind": "citext", "object": "scan_t_code_key"}, ) +
          %({"kind": "expression", "object": "scan_pred"}, {"kind": "stored_column", "object": "scan_t.low"}])],
      ])
      expect(targets.to_h { it.values_at(:relation, :query) }.except("scan_mv", "scan_a_mv", "scan_b_mv")).to eq(
        "scan_part" => counts_query("region::text ~ '[^\\x01-\\x7f]'", "scan_part"),
        "scan_t" => counts_query("body::text ~ '[^\\x01-\\x7f]' OR code::text ~ '[^\\x01-\\x7f]' OR id::text ~ '[^\\x01-\\x7f]' OR low::text ~ '[^\\x01-\\x7f]' OR name::text ~ '[^\\x01-\\x7f]'", "scan_t"),
      )
      expect(targets.to_h { it.values_at(:relation, :size_bytes) }).to eq("scan_mv" => nil, "scan_a_mv" => nil, "scan_b_mv" => nil, "scan_part" => 0, "scan_t" => DB.get(Sequel.function(:pg_table_size, Sequel.cast("scan_t", :regclass))))
    end

    it "scans every text-like column of a table with a plain tsvector column" do
      skip "a plain tsvector column follows the database ctype" if %w[C POSIX].include?(DB[:pg_database].where(datname: Sequel.function(:current_database)).get(:datctype))
      DB.run("CREATE TABLE scan_docs (n int, title text, meta jsonb, doc tsvector)")
      expect(targets.map { it.values_at(:relation, :query) }).to eq([
        ["scan_docs", counts_query("doc::text ~ '[^\\x01-\\x7f]' OR meta::text ~ '[^\\x01-\\x7f]' OR title::text ~ '[^\\x01-\\x7f]'", "scan_docs")],
      ])
    end

    it "counts the rows with a character outside ASCII, and sums the size of the partitions" do
      DB.run(<<~SQL)
        CREATE TABLE "scan_We.ird" ("Na me" text COLLATE scan_c_utf8, k int) PARTITION BY RANGE (k);
        CREATE TABLE "scan_We.ird_a" PARTITION OF "scan_We.ird" FOR VALUES FROM (0) TO (10);
        CREATE TABLE "scan_We.ird_b" PARTITION OF "scan_We.ird" FOR VALUES FROM (10) TO (20);
        CREATE INDEX ON "scan_We.ird" (upper("Na me"));
        INSERT INTO "scan_We.ird" VALUES ('plain', 1), ('Ünïcode', 2), ('emoji 🙂', 11), (NULL, 12);
      SQL
      expect(DB.fetch(targets.first[:query].freeze).single_record.values).to eq(["ctype_scan_counts", 2, 4])
      sizes = %w[scan_We.ird_a scan_We.ird_b].sum { DB.get(Sequel.function(:pg_table_size, Sequel.cast(DB.literal(Sequel.identifier(it)), :regclass))) }
      expect(targets.first[:size_bytes]).to eq(sizes).and be > 0
    end

    it "lists the objects on ICU rules without a scan, with the partition keys and other objects that are not indexes" do
      skip "Postgres is built without ICU" if DB[:pg_collation].where(collprovider: "i").empty?
      DB.run(<<~SQL)
        CREATE COLLATION scan_icu (provider = icu, locale = 'und');
        CREATE TABLE scan_icu_t (name text COLLATE scan_icu, code text COLLATE scan_c_utf8);
        CREATE INDEX scan_icu_sort ON scan_icu_t (name);
        CREATE INDEX scan_icu_lower ON scan_icu_t (lower(name));
        CREATE INDEX scan_icu_expr ON scan_icu_t ((code COLLATE scan_icu));
        CREATE MATERIALIZED VIEW scan_icu_mv AS SELECT upper(name) AS u FROM scan_icu_t;
        ALTER TABLE scan_icu_t ADD CONSTRAINT scan_icu_check CHECK (name < 'm' COLLATE scan_icu);
        CREATE TABLE scan_icu_parted (k text COLLATE scan_icu) PARTITION BY RANGE (k);
        CREATE TABLE scan_icu_outer (n int, k text COLLATE scan_icu) PARTITION BY RANGE (n);
        CREATE TABLE scan_icu_outer_0 PARTITION OF scan_icu_outer FOR VALUES FROM (0) TO (10) PARTITION BY RANGE (k);
        CREATE INDEX scan_icu_bool ON scan_icu_t ((name < 'm'));
        CREATE INDEX scan_icu_partial ON scan_icu_t (code) WHERE name < 'm';
        ALTER TABLE scan_icu_t ADD COLUMN early bool GENERATED ALWAYS AS (name < 'm') STORED;
        CREATE MATERIALIZED VIEW scan_icu_early_mv AS SELECT name FROM scan_icu_t WHERE name < 'm';
        CREATE VIEW scan_icu_v AS SELECT name FROM scan_icu_t WHERE name < 'm';
        CREATE TYPE scan_icu_range AS RANGE (subtype = text, collation = scan_icu);
        CREATE TABLE scan_icu_bparted (k text COLLATE scan_icu) PARTITION BY LIST ((k < 'm'));
      SQL
      expect(targets.map { it.values_at(:action, :relation, :objects) }).to eq([
        ["refresh", "scan_icu_early_mv", %([{"kind": "materialized_view", "object": "scan_icu_early_mv"}])],
        ["refresh", "scan_icu_mv", %([{"kind": "materialized_view", "object": "scan_icu_mv"}])],
        ["reindex", "constraint scan_icu_check on table scan_icu_t", %([{"kind": "icu_object", "object": "constraint scan_icu_check on table scan_icu_t"}])],
        ["reindex", "default value for column early of table scan_icu_t", %([{"kind": "icu_object", "object": "default value for column early of table scan_icu_t"}])],
        ["reindex", "rule _RETURN on view scan_icu_v", %([{"kind": "icu_object", "object": "rule _RETURN on view scan_icu_v"}])],
        ["reindex", "scan_icu_bool", %([{"kind": "sort_order", "object": "scan_icu_bool"}])],
        ["reindex", "scan_icu_bparted", %([{"kind": "partition_key", "object": "scan_icu_bparted"}])],
        ["reindex", "scan_icu_expr", %([{"kind": "sort_order", "object": "scan_icu_expr"}])],
        ["reindex", "scan_icu_lower", %([{"kind": "expression", "object": "scan_icu_lower"}])],
        ["reindex", "scan_icu_lower", %([{"kind": "sort_order", "object": "scan_icu_lower"}])],
        ["reindex", "scan_icu_outer_0", %([{"kind": "partition_key", "object": "scan_icu_outer_0"}])],
        ["reindex", "scan_icu_parted", %([{"kind": "partition_key", "object": "scan_icu_parted"}])],
        ["reindex", "scan_icu_partial", %([{"kind": "sort_order", "object": "scan_icu_partial"}])],
        ["reindex", "scan_icu_sort", %([{"kind": "sort_order", "object": "scan_icu_sort"}])],
        ["reindex", "type scan_icu_range", %([{"kind": "icu_object", "object": "type scan_icu_range"}])],
      ])
    end
  end

  describe "NODE_TREES" do
    it "names every catalog column that holds an expression tree" do
      columns = DB[:pg_attribute].where(atttypid: Sequel.cast("pg_node_tree", :regtype), attnum: 1..).where { attrelid < 16384 }
        .select_map([Sequel.cast(Sequel.cast(:attrelid, :regclass), :text).as(:catalog), :attname]).map { it.join(".") }
      expect(described_class::NODE_TREES.keys).to match_array(columns)
    end
  end

  describe "REFRESH_VERSIONS_SQL" do
    it "records the library version of a collation that has a stale one" do
      DB.run("CREATE COLLATION ctype_scan_stale (provider = icu, locale = 'und', version = '0')")
      DB.run(described_class::REFRESH_VERSIONS_SQL)
      expect(DB[:pg_collation].where(collname: "ctype_scan_stale").get(Sequel.lit("collversion = pg_collation_actual_version(oid)"))).to be true
    end
  end
end
