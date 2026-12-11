  /**
    * Let standbys switch WAL on and checkpoint the primary before taking a
    * backup, so each standby backup starts in a new WAL segment.
    */
GRANT pg_checkpoint TO ubi_replication;
GRANT EXECUTE ON FUNCTION pg_catalog.pg_switch_wal() TO ubi_replication;
