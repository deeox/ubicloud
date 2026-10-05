# frozen_string_literal: true

require "logger"
require_relative "../../common/lib/util"
require_relative "../lib/postgres_lockout"

RSpec.describe PostgresLockout do
  let(:logger) { instance_double(Logger, info: nil, warn: nil) }
  let(:lockout) { described_class.new("17", logger) }

  describe ".lockout_pg_hba" do
    it "returns restrictive pg_hba configuration" do
      config = described_class.lockout_pg_hba

      expect(config).to include("LOCKOUT MODE")
      expect(config).to include("local   all             postgres")
      expect(config).to include("local   all             ubi_monitoring                          peer map=system2monitoring")
      expect(config).to include("hostssl replication     ubi_replication all")
      expect(config).to include("hostssl all             ubi_replication all")
    end

    it "rejects tcp to ubi_admin before the cert entries that would otherwise match it" do
      config = described_class.lockout_pg_hba
      reject = config.index("host    ubi_admin       all             all                     reject")
      cert = config.index("hostssl all             ubi_replication all")

      expect(reject).not_to be_nil
      expect(reject).to be < cert
    end

    # terminate_external_connections spares ubi_wal_listener, so the HBA has to let
    # it back in; otherwise sparing the session only helps a listener that happens to
    # be connected already, and any reconnect during lockout is refused.
    it "lets the wal-listener reconnect, matching the user it is spared under" do
      config = described_class.lockout_pg_hba

      expect(config).to include("hostssl replication     ubi_wal_listener all                    cert map=standby2listener")
      expect(config).to include("hostssl postgres        ubi_wal_listener all                    cert map=standby2listener")
    end
  end

  describe "#terminate_external_connections" do
    it "terminates connections except ubi_replication, ubi_wal_listener and current session" do
      expect(logger).to receive(:info)
        .with("Terminating all existing connections except for the current session and the ubi_replication and ubi_wal_listener users...")
      expect(lockout).to receive(:_run_command)
        .with('sudo -u postgres psql -c "SELECT pg_catalog.pg_terminate_backend(pid) FROM pg_catalog.pg_stat_activity WHERE usename NOT IN (\'ubi_replication\', \'ubi_wal_listener\') AND pid <> pg_catalog.pg_backend_pid();"')

      lockout.terminate_external_connections
    end
  end

  describe "#write_lockout_pg_hba" do
    it "writes the lockout pg_hba config and reloads postgres" do
      expect(lockout).to receive(:safe_write_to_file).with(
        "/etc/postgresql/17/main/pg_hba.conf",
        described_class.lockout_pg_hba,
      )
      expect(logger).to receive(:info).with("Written lockout pg_hba.conf for PostgreSQL 17")
      expect(lockout).to receive(:_run_command).with("sudo", "pg_ctlcluster", "17", "main", "reload")
      expect(logger).to receive(:info).with("Reloaded PostgreSQL 17 configuration to apply lockout pg_hba.conf")
      lockout.write_lockout_pg_hba
    end
  end

  describe "#lockout" do
    it "writes lockout pg_hba and terminates connections in order" do
      expect(lockout).to receive(:write_lockout_pg_hba).ordered
      expect(lockout).to receive(:terminate_external_connections).ordered
      expect(logger).to receive(:info)
        .with("PostgreSQL 17 is now in lockout mode - only UNIX socket connections and ubi_replication are allowed.")

      lockout.lockout
    end
  end
end
