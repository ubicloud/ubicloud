# frozen_string_literal: true

require "csv"
require "json"

# Scans the data behind the glibc case-mapping objects of a Postgres resource
# before it moves from Ubuntu 22.04 (glibc 2.35) to 26.04 (glibc 2.43). That
# change adds case mappings and changes character classes, all outside ASCII.
# The collation audit lists these objects with the action "scan". A table
# whose columns behind them hold only ASCII keeps the same values on the
# target, so its objects need nothing; any other table needs them rebuilt
# after the move. It is fail-closed: an object it cannot resolve to columns,
# or a scan that fails, is reported for review.
class Prog::Postgres::ScanResourceCtype < Prog::Base
  subject_is :postgres_resource

  AUDIT = Prog::Postgres::AuditResourceCollation

  DATABASES_SQL = "SELECT datname FROM pg_database WHERE datallowconn AND datname <> 'template0' ORDER BY datname"

  # The audit's case-mapping objects, as listed by its query in the ctype CTE
  # of TARGETS_SQL. Reusing its query keeps the two from drifting.
  CTYPE_SQL = AUDIT::CTYPE_SQL.chomp.delete_suffix(";")

  # Those whose rules come from glibc.
  AUDIT_OBJECTS_SQL = <<~SQL
    SELECT kind, object FROM ctype WHERE source = 'glibc'
  SQL

  # The trees of objects that go to review, each as the object it belongs to.
  OTHER_NODE_TREES = %w[pg_constraint.conbin pg_attrdef.adbin pg_rewrite.ev_qual pg_trigger.tgqual pg_policy.polqual pg_policy.polwithcheck
    pg_proc.prosqlbody pg_proc.proargdefaults pg_type.typdefaultbin pg_publication_rel.prqual pg_statistic_ext.stxexprs].to_h do |column|
    catalog, tree = column.split(".")
    [column, "SELECT 'icu_object', pg_describe_object('#{catalog}'::regclass, oid, 0), #{tree} FROM #{catalog} WHERE oid >= 16384"]
  end.freeze

  # The catalog columns that hold expression trees, each as the kind and name
  # of what it belongs to, and the tree. A collation used in a tree is there as
  # an OID, the default one included, which pg_depend does not record. A rule
  # of a materialized view is refreshed; another object is for review. A
  # partition's bound follows its parent's key, which is found by itself.
  # Objects from initdb (OID below 16384) are left out, as the system views
  # would otherwise flag every database whose default collation is ICU.
  NODE_TREES = {
    "pg_index.indexprs" => "SELECT 'sort_order', indexrelid::regclass::text, indexprs FROM pg_index WHERE indexrelid >= 16384",
    "pg_index.indpred" => "SELECT 'sort_order', indexrelid::regclass::text, indpred FROM pg_index WHERE indexrelid >= 16384",
    "pg_partitioned_table.partexprs" => "SELECT 'partition_key', partrelid::regclass::text, partexprs FROM pg_partitioned_table WHERE partrelid >= 16384",
    "pg_rewrite.ev_action" => "SELECT CASE WHEN c.relkind = 'm' THEN 'materialized_view' ELSE 'icu_object' END, " \
      "CASE WHEN c.relkind = 'm' THEN c.oid::regclass::text ELSE pg_describe_object('pg_rewrite'::regclass, r.oid, 0) END, r.ev_action " \
      "FROM pg_rewrite r JOIN pg_class c ON c.oid = r.ev_class WHERE r.oid >= 16384",
    "pg_class.relpartbound" => nil,
  }.merge(OTHER_NODE_TREES).freeze

  # The objects on ICU rules, which a new ICU version can change whatever the
  # data: the audit's case-mapping objects and its indexes (sort_order), the
  # partition keys, of partitions that are partitioned too, as Postgres records
  # no dependency on the default collation, and every other object that uses
  # an ICU collation, from pg_depend and the expression trees (icu_object). A
  # kind that a job cannot rebuild goes to the by-hand list, so an object that
  # is not known here makes the verdict "review", not "clean".
  ICU_OBJECTS_SQL = <<~SQL
    WITH icu_colls(oid, collname) AS (
      SELECT oid, collname::text FROM pg_collation WHERE collprovider = 'i'
      UNION ALL
      SELECT 100, 'default' FROM pg_database WHERE datname = current_database() AND datlocprovider = 'i'
    ),
    trees(kind, object, tree) AS (
      #{NODE_TREES.values.compact.join("\n  UNION ALL\n  ")}
    )
    SELECT kind, object FROM ctype WHERE source = 'icu'
    UNION
    SELECT 'sort_order', d.name FROM (#{AUDIT::DETAILS_SQL.chomp.delete_suffix(";")}) d
    WHERE d.kind = 'index' AND d.collname IN (SELECT collname FROM icu_colls)
    UNION
    SELECT 'partition_key', partrelid::regclass::text FROM pg_partitioned_table
    WHERE partcollation::oid[] && ARRAY(SELECT oid FROM icu_colls)
    UNION
    SELECT kind, object FROM trees t
    WHERE EXISTS (SELECT 1 FROM regexp_matches(t.tree::text, ':(?:inputcollid|collid|varcollid|constcollid) (\\d+)', 'g') m
      WHERE m[1]::oid IN (SELECT oid FROM icu_colls))
    UNION
    SELECT CASE WHEN c.relkind = 'm' THEN 'materialized_view' ELSE 'icu_object' END,
      CASE WHEN c.relkind = 'm' THEN c.oid::regclass::text ELSE pg_describe_object(d.classid, d.objid, d.objsubid) END
    FROM pg_depend d
    LEFT JOIN pg_rewrite r ON d.classid = 'pg_rewrite'::regclass AND r.oid = d.objid
    LEFT JOIN pg_class c ON c.oid = r.ev_class
    WHERE d.refclassid = 'pg_collation'::regclass AND d.refobjid IN (SELECT oid FROM icu_colls)
      AND d.classid <> 'pg_class'::regclass AND d.objid >= 16384
  SQL

  # The parts below list the columns each object reads, as (kind, object,
  # relid, attnum), each for one kind of audit row.
  #
  # An index reads its plain key columns (indkey) and the columns in its
  # expressions and predicate (pg_depend). A primary key or unique constraint
  # index has no pg_depend rows, so both are needed.
  INDEX_COLUMNS = <<~SQL
    SELECT a.kind, a.object, i.indrelid, k FROM audit a
    JOIN pg_index i ON i.indexrelid = to_regclass(a.object)
    CROSS JOIN LATERAL unnest(i.indkey::int2[]) k
    WHERE a.kind IN ('expression', 'citext', 'pg_trgm') AND k > 0
    UNION
    SELECT a.kind, a.object, d.refobjid, d.refobjsubid FROM audit a
    JOIN pg_depend d ON d.classid = 'pg_class'::regclass AND d.objid = to_regclass(a.object)
      AND d.refclassid = 'pg_class'::regclass AND d.refobjsubid > 0
    WHERE a.kind IN ('expression', 'citext', 'pg_trgm')
  SQL

  # A stored generated column reads the columns in its expression. Postgres
  # also records the expression as depending on the column itself.
  GENERATED_COLUMNS = <<~SQL
    SELECT a.kind, a.object, d.refobjid, d.refobjsubid FROM audit a
    JOIN pg_attribute att ON att.attgenerated = 's' AND format('%s.%I', att.attrelid::regclass, att.attname) = a.object
    JOIN pg_attrdef ad ON ad.adrelid = att.attrelid AND ad.adnum = att.attnum
    JOIN pg_depend d ON d.classid = 'pg_attrdef'::regclass AND d.objid = ad.oid
      AND d.refclassid = 'pg_class'::regclass AND d.refobjsubid > 0
    WHERE a.kind = 'stored_column'
  SQL

  # A plain tsvector column is filled by a trigger or the application, so its
  # source is unknown: every text-like column of its table, itself included.
  # Its own lexemes are not enough, as a character that became a letter was
  # dropped from them as a separator.
  TSVECTOR_COLUMNS = <<~SQL
    SELECT a.kind, a.object, att.attrelid, col.attnum FROM audit a
    JOIN pg_attribute att ON att.attgenerated = '' AND att.atttypid = 'tsvector'::regtype
      AND format('%s.%I', att.attrelid::regclass, att.attname) = a.object
    JOIN pg_attribute col ON col.attrelid = att.attrelid AND col.attnum > 0 AND NOT col.attisdropped
    JOIN pg_type t ON t.oid = col.atttypid
    WHERE a.kind = 'stored_column' AND t.typcategory IN ('S', 'A', 'U')
  SQL

  # A table check constraint reads the columns in conkey. A domain check
  # constraint reads every table column of the domain type.
  CHECK_COLUMNS = <<~SQL
    SELECT a.kind, a.object, con.conrelid, k FROM audit a
    JOIN pg_constraint con ON con.contype = 'c' AND con.conrelid <> 0
      AND format('%s.%I', con.conrelid::regclass, con.conname) = a.object
    CROSS JOIN LATERAL unnest(con.conkey) k
    WHERE a.kind = 'check_constraint'
    UNION
    SELECT a.kind, a.object, att.attrelid, att.attnum FROM audit a
    JOIN pg_constraint con ON con.contype = 'c' AND con.contypid <> 0
      AND format('%s.%I', con.contypid::regtype, con.conname) = a.object
    JOIN pg_attribute att ON att.atttypid = con.contypid AND att.attnum > 0 AND NOT att.attisdropped
    JOIN pg_class r ON r.oid = att.attrelid AND r.relkind IN ('r', 'p') AND NOT r.relispartition
    WHERE a.kind = 'check_constraint'
  SQL

  # Postgres records each column a partition key reads, plain or in an
  # expression, as an internal dependency of that column on its own table.
  PARTITION_KEY_COLUMNS = <<~SQL
    SELECT a.kind, a.object, d.objid, d.objsubid FROM audit a
    JOIN pg_depend d ON d.classid = 'pg_class'::regclass AND d.objid = to_regclass(a.object) AND d.objsubid > 0
      AND d.refclassid = 'pg_class'::regclass AND d.refobjid = d.objid AND d.refobjsubid = 0 AND d.deptype = 'i'
    WHERE a.kind = 'partition_key'
  SQL

  # One row per table: its objects, and a query that counts its rows with a
  # character outside ASCII (0x01-0x7F) in any column they read, and its size
  # with its partitions (pg_partition_tree has no rows for a table that is not
  # partitioned). The regex compares code points only, so glibc cannot change
  # its answer. The query prints a marker, so its counts can be found in the
  # journal. A materialized view gets "refresh", as does every one that reads
  # from it, directly or through views, as its rows came from the old ones.
  # The views come in the order of their dependencies, so each refresh reads
  # refreshed rows. An object with no columns found gets "unresolved", so it
  # is not passed as safe.
  TARGETS_SQL = <<~SQL.freeze
    WITH RECURSIVE ctype AS (#{CTYPE_SQL}),
    audit AS (#{AUDIT_OBJECTS_SQL.chomp}),
    icu AS (#{ICU_OBJECTS_SQL.chomp}),
    cols(kind, object, relid, attnum) AS (
      #{[INDEX_COLUMNS, GENERATED_COLUMNS, TSVECTOR_COLUMNS, CHECK_COLUMNS, PARTITION_KEY_COLUMNS].join("UNION\n").chomp}
    ),
    mv_tree(oid, depth) AS (
      SELECT to_regclass(object)::oid, 0 FROM (SELECT object FROM audit WHERE kind = 'materialized_view' UNION SELECT object FROM icu WHERE kind = 'materialized_view') m
      UNION
      SELECT r.ev_class, t.depth + 1 FROM mv_tree t
      JOIN pg_depend d ON d.classid = 'pg_rewrite'::regclass AND d.refclassid = 'pg_class'::regclass AND d.refobjid = t.oid
      JOIN pg_rewrite r ON r.oid = d.objid AND r.ev_class <> t.oid
      JOIN pg_class v ON v.oid = r.ev_class AND v.relkind IN ('m', 'v')
      WHERE t.depth < 100
    ),
    refresh AS (
      SELECT t.oid::regclass::text AS object, max(t.depth) AS depth FROM mv_tree t JOIN pg_class c ON c.oid = t.oid AND c.relkind = 'm' GROUP BY t.oid
    )
    SELECT action, relation, objects, size_bytes, query FROM (
      SELECT 'scan' AS action, c.relid::regclass::text AS relation,
        jsonb_agg(DISTINCT jsonb_build_object('kind', c.kind, 'object', c.object))::text AS objects,
        coalesce((SELECT sum(pg_table_size(relid))::bigint FROM pg_partition_tree(c.relid)), pg_table_size(c.relid)) AS size_bytes,
        format('SELECT %L AS marker, count(*) FILTER (WHERE %s) AS nonascii, count(*) AS total FROM %s', 'ctype_scan_counts',
          string_agg(DISTINCT format('%I::text ~ ''[^\\x01-\\x7f]''', att.attname), ' OR '), c.relid::regclass) AS query,
        NULL::int AS depth
      FROM cols c JOIN pg_attribute att ON att.attrelid = c.relid AND att.attnum = c.attnum
      GROUP BY c.relid
      UNION ALL
      SELECT 'unresolved', object, jsonb_build_array(jsonb_build_object('kind', kind, 'object', object))::text, NULL, NULL, NULL
      FROM audit a
      WHERE kind <> 'materialized_view' AND NOT EXISTS (SELECT 1 FROM cols c WHERE c.kind = a.kind AND c.object = a.object)
      UNION ALL
      SELECT 'reindex', object, jsonb_build_array(jsonb_build_object('kind', kind, 'object', object))::text, NULL, NULL, NULL
      FROM icu WHERE kind <> 'materialized_view'
      UNION ALL
      SELECT 'refresh', object, jsonb_build_array(jsonb_build_object('kind', 'materialized_view', 'object', object))::text, NULL, NULL, depth
      FROM refresh
    ) t
    ORDER BY action, depth, relation, objects;
  SQL

  # The journal line with a scan's counts, after the journal's own prefix.
  COUNTS_LINE = /ctype_scan_counts,(\d+),(\d+)$/

  # journald can receive a unit's output after the unit has exited, so a log
  # without the counts is read again this many times before the scan counts
  # as failed.
  LOG_READ_LIMIT = 12

  # The audit kinds that are indexes, which a REINDEX rebuilds.
  INDEX_KINDS = %w[expression citext pg_trgm sort_order].freeze

  REFRESH_VERSIONS_SQL = <<~SQL
    DO $do$
    DECLARE
      c regcollation;
    BEGIN
      FOR c IN SELECT oid FROM pg_collation WHERE collversion <> pg_collation_actual_version(oid)
        AND collencoding IN (-1, (SELECT encoding FROM pg_database WHERE datname = current_database())) LOOP
        EXECUTE format('ALTER COLLATION %s REFRESH VERSION', c);
      END LOOP;
      IF (SELECT datcollversion <> pg_database_collation_actual_version(oid) FROM pg_database WHERE datname = current_database()) THEN
        EXECUTE format('ALTER DATABASE %I REFRESH COLLATION VERSION', current_database());
      END IF;
    END
    $do$
  SQL

  EMPTY_RESULT = {"safe" => 0, "rebuild" => [], "reindex" => [], "large" => [], "failed" => [], "refresh" => [], "unresolved" => []}.freeze

  frame_reader :max_table_gib, :min_table_mib
  frame_accessor :databases, :targets, :step, :results, :log_reads

  # A table larger than max_table_gib is not scanned, but listed as "large"
  # for a scan on a fork. A table smaller than min_table_mib whose objects are
  # all indexes is not scanned either, but its indexes are rebuilt. nil scans
  # every table, as on a fork.
  def self.assemble(postgres_resource_id, max_table_gib: 10, min_table_mib: 100)
    Strand.create(prog: "Postgres::ScanResourceCtype", label: "start",
      stack: [{"subject_id" => postgres_resource_id, "max_table_gib" => max_table_gib, "min_table_mib" => min_table_mib}])
  end

  def before_run
    pop "postgres resource is gone" if postgres_resource.nil? || postgres_resource.destroying_set?
  end

  label def start
    register_deadline(nil, 24 * 60 * 60, page: false, message: "finish scanning databases")
    hop_list_databases
  end

  label def list_databases
    databases = CSV.parse(server.run_query(DATABASES_SQL)).map(&:first)
    pop({"msg" => "unreachable", "error" => "no databases returned"}) if databases.empty?
    self.databases = databases
    self.results = {}
    self.step = 0
    hop_list_targets
  rescue Sshable::SshError => e
    pop({"msg" => "unreachable", "error" => e.stderr.lines.first.to_s.strip})
  end

  # Lists the tables to scan in the next database, and records the objects
  # that need no scan and the tables too large to scan here.
  label def list_targets
    database = databases[results.size]
    rows = CSV.parse(server.run_query(TARGETS_SQL, dbname: PostgresServer.conninfo(database))).map do |action, relation, objects, size_bytes, query|
      {"action" => action, "relation" => relation, "objects" => JSON.parse(objects).map { "#{it["kind"]}: #{it["object"]}" }, "size_bytes" => size_bytes&.to_i, "query" => query}
    end
    scans, others = rows.partition { it["query"] }
    large, scans = scans.partition { max_table_gib && it["size_bytes"] > max_table_gib * 2**30 }
    small, scans = scans.partition do |scan|
      min_table_mib && scan["size_bytes"] < min_table_mib * 2**20 && scan["objects"].all? { INDEX_KINDS.include?(it.split(": ", 2).first) }
    end
    outcome = (others + small.map { it.merge("action" => "reindex") }).group_by { it["action"] }.transform_values { it.flat_map { it["objects"] } }
    start_database(database, scans, outcome.merge("large" => large.map { it.slice("relation", "objects", "size_bytes") }))
  rescue Sshable::SshError => e
    start_database(database, [], {"failed" => [{"error" => e.stderr.lines.first.to_s.strip}]})
  end

  # Scans one table at a time through the daemonizer, as a scan can outlast a
  # strand lease. The query goes in as an argument and the counts come back
  # through the journal, so nothing is written to a file on the server. On a
  # failure, the log tail keeps the psql error with its DETAIL and CONTEXT
  # lines after the systemd lines.
  label def wait_table_scan
    if targets.empty?
      hop_report if results.size == databases.size
      hop_list_targets
    end

    target = targets.first
    case server.vm.sshable.d_check(unit)
    when "NotStarted"
      server.vm.sshable.d_run(unit, "sudo", "-u", "postgres", "psql", "-U", "postgres", "-X", "-d", PostgresServer.conninfo(database),
        "-t", "--csv", "-v", "ON_ERROR_STOP=1", "-c", target["query"])
    when "Succeeded"
      log = server.vm.sshable.d_logs(unit, lines: 20)
      if (counts = log.scan(COUNTS_LINE).last)
        nonascii, total = counts.map(&:to_i)
        record(nonascii.zero? ? {"safe" => 1} : {"rebuild" => [target.slice("relation", "objects", "size_bytes").merge("nonascii" => nonascii, "total" => total)]})
      elsif (self.log_reads = log_reads.to_i + 1) >= LOG_READ_LIMIT
        record("failed" => [target.slice("relation", "objects").merge("error" => ["no counts in the log"] + log.lines.map(&:chomp))])
      end
    when "Failed"
      error = server.vm.sshable.d_logs(unit, lines: 20).lines.map(&:chomp)
      record("failed" => [target.slice("relation", "objects").merge("error" => error)])
    end

    nap 5
  end

  label def report
    self.results = results.transform_values { EMPTY_RESULT.merge(it) }
    rebuild, reindex, large, failed, refresh, unresolved = %w[rebuild reindex large failed refresh unresolved].map do |key|
      results.select { |_, result| result[key].any? }.keys
    end
    jobs, by_hand = reindex_work
    msg = if failed.any? || unresolved.any? || by_hand.any?
      "review"
    elsif large.any?
      "fork_scan"
    elsif rebuild.any? || reindex.any?
      "rebuild"
    else
      "clean"
    end

    result = {"msg" => msg, "rebuild_databases" => rebuild, "reindex_databases" => reindex, "large_databases" => large, "failed_databases" => failed,
              "refresh_databases" => refresh, "unresolved_databases" => unresolved, "databases" => results, "by_hand" => by_hand}
    result.update("reindex_jobs" => jobs, "reindex_script" => reindex_script(jobs)) if %w[clean rebuild].include?(msg)
    Clog.emit("postgres ctype scan", {postgres_ctype_scan: result.merge("resource" => postgres_resource.ubid)})
    pop result
  end

  # The jobs for ConvergePostgresResource's reindex_jobs, as SQL statements by
  # database, and the other objects, for work by hand.
  def reindex_work
    jobs = {}
    by_hand = []
    results.each do |database, result|
      kinds = (result["rebuild"].flat_map { it["objects"] } + result["reindex"]).map { it.split(": ", 2) }
      indexes, others = kinds.partition { |kind, _| INDEX_KINDS.include?(kind) }
      jobs[database] = indexes.map { |_, name| "REINDEX INDEX #{name}" }.uniq +
        result["refresh"].map { "REFRESH MATERIALIZED VIEW #{it.split(": ", 2).last}" } + [REFRESH_VERSIONS_SQL]
      by_hand.concat(others.map { |kind, name| "#{database}: #{kind}: #{name}" })
    end
    [jobs, by_hand]
  end

  # A console script that runs the jobs by hand, one daemonizer unit per
  # database. Names come from the customer, so each goes in through inspect,
  # and the units are numbered, as a database name need not be a valid unit
  # name.
  def reindex_script(jobs)
    <<~RUBY
      pg = udec(#{postgres_resource.ubid.inspect})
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

  # A caught-up standby is read when there is one, so the full-table scans
  # stay off the primary. A standby that is still catching up refuses
  # connections.
  def server
    @server ||= begin
      server = postgres_resource.representative_server
      pop({"msg" => "skipped", "reason" => "no representative server"}) unless server&.vm
      (server.primary? && postgres_resource.servers_dataset.exclude(vm_id: nil).first(timeline_access: "fetch", synchronization_status: "ready")) || server
    end
  end

  def database
    databases[results.size - 1]
  end

  def start_database(database, targets, outcome)
    self.results = results.merge(database => EMPTY_RESULT.merge(outcome))
    self.targets = targets
    hop_wait_table_scan
  end

  def unit
    "ctype_scan_#{strand.ubid}_#{step}"
  end

  # Merges a table's outcome into its database result, then cleans up its
  # unit and moves to the next table. The frame is saved only when the label
  # returns, so if the clean fails, the next run reads the same unit again.
  def record(outcome)
    self.results = results.merge(database => results[database].merge(outcome) { |_, old, new| old + new })
    server.vm.sshable.d_clean(unit)
    self.targets = targets.drop(1)
    self.step = step + 1
    self.log_reads = 0
  end
end
