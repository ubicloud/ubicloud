# frozen_string_literal: true

module Metrics
  TimeSeries = Data.define(:labels, :query)
  MetricDefinition = Data.define(:name, :description, :unit, :series)

  POSTGRES_METRICS = {
    cpu_usage:
    MetricDefinition.new(
      name: "CPU Usage",
      description: "Percentage of CPU used by the system",
      unit: "%",
      series: [
        TimeSeries.new(
          labels: {},
          query: "avg(rate(node_cpu_seconds_total{mode=~\"(iowait|user|system|steal|softirq)\", ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"}[1m])) by (mode) * 100",
        ),
      ],
    ),
    load_average:
    MetricDefinition.new(
      name: "Load Average",
      description: "System load average over different time periods",
      unit: nil,
      series: [
        TimeSeries.new(
          labels: {name: "1 minute"},
          query: "sum(node_load1{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"})",
        ),
        TimeSeries.new(
          labels: {name: "5 minutes"},
          query: "sum(node_load5{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"})",
        ),
        TimeSeries.new(
          labels: {name: "15 minutes"},
          query: "sum(node_load15{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"})",
        ),
      ],
    ),
    memory_usage:
    MetricDefinition.new(
      name: "Memory Usage",
      description: "Total memory usage vs cache & buffers",
      unit: "%",
      series: [
        TimeSeries.new(
          labels: {name: "Used Memory"},
          query: "sum((1 - (node_memory_MemAvailable_bytes{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"} / node_memory_MemTotal_bytes{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"})) * 100)",
        ),
        TimeSeries.new(
          labels: {name: "Cache & Buffers"},
          query: "sum((node_memory_Cached_bytes{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"} + node_memory_Buffers_bytes{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"}) / node_memory_MemTotal_bytes{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"} * 100)",
        ),
        TimeSeries.new(
          labels: {name: "Committed Memory"},
          query: "sum(node_memory_Committed_AS_bytes{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"} / node_memory_CommitLimit_bytes{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"} * 100)",
        ),
      ],
    ),
    disk_usage:
    MetricDefinition.new(
      name: "Disk Usage",
      description: "Disk space utilization",
      unit: "%",
      series: [
        TimeSeries.new(
          labels: {name: "Used Space"},
          query: "100 - (sum(node_filesystem_avail_bytes{mountpoint=\"/dat\", ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"} / node_filesystem_size_bytes{mountpoint=\"/dat\", ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"}) * 100)",
        ),
      ],
    ),
    disk_io:
    MetricDefinition.new(
      name: "Disk I/O",
      description: "I/O operations per second",
      unit: "IOPS",
      series: [
        TimeSeries.new(
          labels: {name: "Reads"},
          query: "sum(rate(node_disk_reads_completed_total{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"}[1m]))",
        ),
        TimeSeries.new(
          labels: {name: "Writes"},
          query: "sum(rate(node_disk_writes_completed_total{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"}[1m]))",
        ),
      ],
    ),
    network_traffic:
    MetricDefinition.new(
      name: "Network Traffic",
      description: "Incoming and outgoing network traffic",
      unit: "bytes/s",
      series: [
        TimeSeries.new(
          labels: {name: "Received"},
          query: "sum(rate(node_network_receive_bytes_total{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"}[1m]))",
        ),
        TimeSeries.new(
          labels: {name: "Transmitted"},
          query: "sum(rate(node_network_transmit_bytes_total{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"}[1m]))",
        ),
      ],
    ),
    connection_count:
    MetricDefinition.new(
      name: "Connection Count",
      description: "Database activity metrics",
      unit: "count",
      series: [
        TimeSeries.new(
          labels: {name: "Active"},
          query: "sum(pg_stat_activity_count{state=\"active\", ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"})",
        ),
        TimeSeries.new(
          labels: {name: "Total"},
          query: "sum(pg_stat_activity_count{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"})",
        ),
      ],
    ),
    cache_hit_ratio:
    MetricDefinition.new(
      name: "Cache Hit Ratio",
      description: "Percentage of cache hits vs reads",
      unit: "%",
      series: [
        TimeSeries.new(
          labels: {},
          query: "sum(rate(pg_stat_database_blks_hit{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"}[1m])) / (sum(rate(pg_stat_database_blks_hit{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"}[1m])) + sum(rate(pg_stat_database_blks_read{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"}[1m]))) * 100",
        ),
      ],
    ),
    operation_throughput:
    MetricDefinition.new(
      name: "Operation Throughput",
      description: "Fetch, insert, update, delete operations per second",
      unit: "ops/s",
      series: [
        TimeSeries.new(
          labels: {name: "Fetch"},
          query: "sum(rate(pg_stat_database_tup_fetched{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"}[1m]))",
        ),
        TimeSeries.new(
          labels: {name: "Insert"},
          query: "sum(rate(pg_stat_database_tup_inserted{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"}[1m]))",
        ),
        TimeSeries.new(
          labels: {name: "Update"},
          query: "sum(rate(pg_stat_database_tup_updated{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"}[1m]))",
        ),
        TimeSeries.new(
          labels: {name: "Delete"},
          query: "sum(rate(pg_stat_database_tup_deleted{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"}[1m]))",
        ),
      ],
    ),
    deadlocks:
    MetricDefinition.new(
      name: "Deadlocks",
      description: "Deadlocks per second",
      unit: "deadlocks/s",
      series: [
        TimeSeries.new(
          labels: {},
          query: "sum(rate(pg_stat_database_deadlocks{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"}[1m]))",
        ),
      ],
    ),
    database_size:
    MetricDefinition.new(
      name: "Database Size",
      description: "Top 5 databases by size",
      unit: "bytes",
      series: [
        TimeSeries.new(
          labels: {},
          query: "topk(5, sum(pg_database_size_bytes{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\", datname!~\"template0|template1\"}) by (datname))",
        ),
      ],
    ),
    transactions:
    MetricDefinition.new(
      name: "Transactions",
      description: "Committed vs rolled back transactions",
      unit: "count/s",
      series: [
        TimeSeries.new(
          labels: {name: "Commits"},
          query: "sum(rate(pg_stat_database_xact_commit{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"}[1m]))",
        ),
        TimeSeries.new(
          labels: {name: "Rollbacks"},
          query: "sum(rate(pg_stat_database_xact_rollback{ubicloud_resource_id=\"$ubicloud_resource_id\", ubicloud_resource_role=\"primary\"}[1m]))",
        ),
      ],
    ),
  }.freeze

  KUBERNETES_METRICS = {
    cpu_usage:
    MetricDefinition.new(
      name: "CPU Usage",
      description: "Percentage of CPU used per node",
      unit: "%",
      series: [
        TimeSeries.new(
          labels: {},
          query: "(1 - avg by (instance) (rate(node_cpu_seconds_total{mode=\"idle\", ubicloud_resource_id=\"$ubicloud_resource_id\"}[1m]))) * 100",
        ),
      ],
    ),
    load_average:
    MetricDefinition.new(
      name: "Load Average",
      description: "System load average over the last minute",
      unit: nil,
      series: [
        TimeSeries.new(
          labels: {},
          query: "sum by (instance) (node_load1{ubicloud_resource_id=\"$ubicloud_resource_id\"})",
        ),
      ],
    ),
    memory_usage:
    MetricDefinition.new(
      name: "Memory Usage",
      description: "Percentage of memory in use per node",
      unit: "%",
      series: [
        TimeSeries.new(
          labels: {},
          query: "sum by (instance) ((1 - (node_memory_MemAvailable_bytes{ubicloud_resource_id=\"$ubicloud_resource_id\"} / node_memory_MemTotal_bytes{ubicloud_resource_id=\"$ubicloud_resource_id\"})) * 100)",
        ),
      ],
    ),
    disk_usage:
    MetricDefinition.new(
      name: "Disk Usage",
      description: "Root filesystem utilization per node",
      unit: "%",
      series: [
        TimeSeries.new(
          labels: {},
          query: "max by (instance) (100 - (node_filesystem_avail_bytes{mountpoint=\"/\", ubicloud_resource_id=\"$ubicloud_resource_id\"} / node_filesystem_size_bytes{mountpoint=\"/\", ubicloud_resource_id=\"$ubicloud_resource_id\"} * 100))",
        ),
      ],
    ),
    disk_io:
    MetricDefinition.new(
      name: "Disk I/O",
      description: "I/O operations per second",
      unit: "IOPS",
      series: [
        TimeSeries.new(
          labels: {name: "Reads"},
          query: "sum by (instance) (rate(node_disk_reads_completed_total{ubicloud_resource_id=\"$ubicloud_resource_id\"}[1m]))",
        ),
        TimeSeries.new(
          labels: {name: "Writes"},
          query: "sum by (instance) (rate(node_disk_writes_completed_total{ubicloud_resource_id=\"$ubicloud_resource_id\"}[1m]))",
        ),
      ],
    ),
    network_traffic:
    MetricDefinition.new(
      name: "Network Traffic",
      description: "Incoming and outgoing network traffic",
      unit: "bytes/s",
      series: [
        TimeSeries.new(
          labels: {name: "Received"},
          query: "sum by (instance) (rate(node_network_receive_bytes_total{ubicloud_resource_id=\"$ubicloud_resource_id\"}[1m]))",
        ),
        TimeSeries.new(
          labels: {name: "Transmitted"},
          query: "sum by (instance) (rate(node_network_transmit_bytes_total{ubicloud_resource_id=\"$ubicloud_resource_id\"}[1m]))",
        ),
      ],
    ),
    api_request_rate:
    MetricDefinition.new(
      name: "API Server Requests",
      description: "API server request rate by response code",
      unit: "req/s",
      series: [
        TimeSeries.new(
          labels: {},
          query: "sum by (code) (ubicloud:apiserver_request:rate5m{ubicloud_resource_id=\"$ubicloud_resource_id\"})",
        ),
      ],
    ),
    api_request_latency:
    MetricDefinition.new(
      name: "API Server Latency",
      description: "99th percentile API server request duration by verb",
      unit: "seconds",
      series: [
        TimeSeries.new(
          labels: {},
          query: "max by (verb) (ubicloud:apiserver_latency_seconds:p99{ubicloud_resource_id=\"$ubicloud_resource_id\"})",
        ),
      ],
    ),
    api_inflight_requests:
    MetricDefinition.new(
      name: "API Server Inflight Requests",
      description: "Requests the API server is currently serving",
      unit: "count",
      series: [
        TimeSeries.new(
          labels: {},
          query: "sum by (request_kind) (apiserver_current_inflight_requests{ubicloud_resource_id=\"$ubicloud_resource_id\"})",
        ),
      ],
    ),
    pending_pods:
    MetricDefinition.new(
      name: "Pending Pods",
      description: "Pods waiting to be scheduled, by scheduler queue",
      unit: "count",
      series: [
        TimeSeries.new(
          labels: {},
          query: "max by (queue) (scheduler_pending_pods{ubicloud_resource_id=\"$ubicloud_resource_id\"})",
        ),
      ],
    ),
    cluster_database_size:
    MetricDefinition.new(
      name: "Cluster Database Size",
      description: "Size of the cluster state database",
      unit: "bytes",
      series: [
        TimeSeries.new(
          labels: {},
          query: "max(apiserver_storage_size_bytes{ubicloud_resource_id=\"$ubicloud_resource_id\"})",
        ),
      ],
    ),
    cluster_objects:
    MetricDefinition.new(
      name: "Cluster Objects",
      description: "Number of objects stored in the cluster state database",
      unit: "count",
      series: [
        TimeSeries.new(
          labels: {},
          query: "max(ubicloud:apiserver_storage_objects:total{ubicloud_resource_id=\"$ubicloud_resource_id\"})",
        ),
      ],
    ),
  }.freeze

  ADMIN_POSTGRES_METRICS = {
    archival_backlog:
    MetricDefinition.new(
      name: "Archival Backlog",
      description: "Number of WAL files pending archival",
      unit: "count",
      series: [
        TimeSeries.new(
          labels: {name: "Pending WAL files"},
          query: "ubicloud_pg_archival_backlog{ubicloud_resource_id=\"$ubicloud_resource_id\"}",
        ),
      ],
    ),
    wal_lag:
    MetricDefinition.new(
      name: "WAL Lag",
      description: "WAL replication lag from primary",
      unit: "bytes",
      series: [
        TimeSeries.new(
          labels: {name: "Lag"},
          query: "max(ubicloud_pg_wal_lsn_bytes{ubicloud_resource_id=\"$ubicloud_resource_id\"}) - ubicloud_pg_wal_lsn_bytes{ubicloud_resource_id=\"$ubicloud_resource_id\"}",
        ),
      ],
    ),
    replay_lag:
    MetricDefinition.new(
      name: "Replay Lag",
      description: "Replication replay lag (standbys/replicas)",
      unit: "seconds",
      series: [
        TimeSeries.new(
          labels: {name: "Lag"},
          query: "time() - ubicloud_pg_last_xact_replay_timestamp_seconds{ubicloud_resource_id=\"$ubicloud_resource_id\"}",
        ),
      ],
    ),
  }.freeze

  GITHUB_RUNNER_METRICS = {
    cpu_usage:
    MetricDefinition.new(
      name: "CPU Usage",
      description: "Percentage of CPU time spent in each mode",
      unit: "%",
      series: [
        TimeSeries.new(
          labels: {mode: "user"},
          query: "sum(runner_cpu_load_user{ubicloud_resource_id=\"$ubicloud_resource_id\"})",
        ),
        TimeSeries.new(
          labels: {mode: "system"},
          query: "sum(runner_cpu_load_system{ubicloud_resource_id=\"$ubicloud_resource_id\"})",
        ),
        TimeSeries.new(
          labels: {mode: "iowait"},
          query: "sum(runner_cpu_load_iowait{ubicloud_resource_id=\"$ubicloud_resource_id\"})",
        ),
        TimeSeries.new(
          labels: {mode: "steal"},
          query: "sum(runner_cpu_load_steal{ubicloud_resource_id=\"$ubicloud_resource_id\"})",
        ),
        TimeSeries.new(
          labels: {mode: "nice"},
          query: "sum(runner_cpu_load_nice{ubicloud_resource_id=\"$ubicloud_resource_id\"})",
        ),
      ],
    ),
    load_average:
    MetricDefinition.new(
      name: "Load Average",
      description: "Average number of runnable and uninterruptible tasks",
      unit: "count",
      series: [
        TimeSeries.new(
          labels: {name: "1m"},
          query: "sum(runner_queue_ldavg_1{ubicloud_resource_id=\"$ubicloud_resource_id\"})",
        ),
        TimeSeries.new(
          labels: {name: "5m"},
          query: "sum(runner_queue_ldavg_5{ubicloud_resource_id=\"$ubicloud_resource_id\"})",
        ),
        TimeSeries.new(
          labels: {name: "15m"},
          query: "sum(runner_queue_ldavg_15{ubicloud_resource_id=\"$ubicloud_resource_id\"})",
        ),
      ],
    ),
    memory_usage:
    MetricDefinition.new(
      name: "Memory Usage",
      description: "Memory in use, available, and used for the page cache",
      unit: "bytes",
      series: [
        TimeSeries.new(
          labels: {name: "Used"},
          query: "sum(runner_memory_memused{ubicloud_resource_id=\"$ubicloud_resource_id\"}) * 1024",
        ),
        TimeSeries.new(
          labels: {name: "Available"},
          query: "sum(runner_memory_avail{ubicloud_resource_id=\"$ubicloud_resource_id\"}) * 1024",
        ),
        TimeSeries.new(
          labels: {name: "Cached"},
          query: "sum(runner_memory_cached{ubicloud_resource_id=\"$ubicloud_resource_id\"}) * 1024",
        ),
      ],
    ),
    disk_usage:
    MetricDefinition.new(
      name: "Disk Usage",
      description: "Percentage of the root filesystem in use",
      unit: "%",
      series: [
        TimeSeries.new(
          labels: {name: "Used"},
          query: "sum(runner_filesystems_fsused_percent{ubicloud_resource_id=\"$ubicloud_resource_id\"})",
        ),
      ],
    ),
    disk_io:
    MetricDefinition.new(
      name: "Disk Throughput",
      description: "Bytes read from and written to the root disk",
      unit: "bytes/s",
      series: [
        TimeSeries.new(
          labels: {name: "Read"},
          query: "sum(runner_disk_rkb{ubicloud_resource_id=\"$ubicloud_resource_id\"}) * 1024",
        ),
        TimeSeries.new(
          labels: {name: "Write"},
          query: "sum(runner_disk_wkb{ubicloud_resource_id=\"$ubicloud_resource_id\"}) * 1024",
        ),
      ],
    ),
    network_traffic:
    MetricDefinition.new(
      name: "Network Traffic",
      description: "Incoming and outgoing network traffic",
      unit: "bytes/s",
      series: [
        TimeSeries.new(
          labels: {name: "Received"},
          query: "sum(runner_net_dev_rxkb{ubicloud_resource_id=\"$ubicloud_resource_id\"}) * 1024",
        ),
        TimeSeries.new(
          labels: {name: "Transmitted"},
          query: "sum(runner_net_dev_txkb{ubicloud_resource_id=\"$ubicloud_resource_id\"}) * 1024",
        ),
      ],
    ),
  }.freeze
end
