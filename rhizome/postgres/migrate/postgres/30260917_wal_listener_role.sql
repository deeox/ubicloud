  /**
    * Dedicated role for the wal-listener.
    *
    * It needs REPLICATION for the streaming connection and pg_read_all_stats for
    * the control loop's pg_stat_replication reads.
    */
DO $$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'ubi_wal_listener') THEN CREATE ROLE ubi_wal_listener WITH REPLICATION LOGIN; END IF; END $$;
GRANT pg_read_all_stats TO ubi_wal_listener;
