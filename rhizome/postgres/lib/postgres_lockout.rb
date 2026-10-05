# frozen_string_literal: true

require_relative "../../common/lib/util"

class PostgresLockout
  def initialize(version, logger)
    @version = Integer(version)
    @logger = logger
  end

  def self.lockout_pg_hba
    # pg_hba.conf that only allows UNIX socket connections and connections from
    # the ubi_replication and ubi_wal_listener users
    <<-PG_HBA
# PostgreSQL Client Authentication Configuration File - LOCKOUT MODE
# ================================================================
#
# This configuration restricts connections to UNIX sockets only
# and the ubi_replication and ubi_wal_listener users for replication.

# TYPE  DATABASE        USER            ADDRESS                 METHOD
# Database administrative login by Unix domain socket
local   all             postgres                                peer map=system2postgres

# Allow connections from localhost with ubi_monitoring OS user as
# ubi_monitoring database user. Mirrors the system2monitoring map
# from rhizome/postgres/bin/configure; pg_ident is not rewritten
# during lockout, so the map still resolves.
local   all             ubi_monitoring                          peer map=system2monitoring

# Reject all TCP connections to ubi_admin database.
host    ubi_admin       all             all                     reject

# Allow replication connection using special replication user for
# HA standbys (SSL connections from ubi_replication user only)
hostssl replication     ubi_replication all                     cert map=standby2replication
hostssl all             ubi_replication all                     cert map=standby2replication

# The wal-listener is a synchronous quorum member, so terminate_external_connections
# spares it. Without a network rule it could not come back: a listener that is not
# already connected, or that drops mid-lockout, would be refused and the primary
# would lose its second acker exactly when durability matters. Mirrors the
# standby2listener map from rhizome/postgres/bin/configure, which pg_ident keeps.
hostssl replication     ubi_wal_listener all                    cert map=standby2listener
hostssl postgres        ubi_wal_listener all                    cert map=standby2listener
    PG_HBA
  end

  def write_lockout_pg_hba
    safe_write_to_file("/etc/postgresql/#{@version}/main/pg_hba.conf", PostgresLockout.lockout_pg_hba)
    @logger.info("Written lockout pg_hba.conf for PostgreSQL #{@version}")
    r "sudo", "pg_ctlcluster", @version.to_s, "main", "reload"
    @logger.info("Reloaded PostgreSQL #{@version} configuration to apply lockout pg_hba.conf")
  end

  def terminate_external_connections
    @logger.info("Terminating all existing connections except for the current session and the ubi_replication and ubi_wal_listener users...")
    r "sudo -u postgres psql -c \"SELECT pg_catalog.pg_terminate_backend(pid) FROM pg_catalog.pg_stat_activity WHERE usename NOT IN ('ubi_replication', 'ubi_wal_listener') AND pid <> pg_catalog.pg_backend_pid();\""
  end

  def lockout
    write_lockout_pg_hba
    terminate_external_connections
    @logger.info("PostgreSQL #{@version} is now in lockout mode - only UNIX socket connections and ubi_replication are allowed.")
  end
end
