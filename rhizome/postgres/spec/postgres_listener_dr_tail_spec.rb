# frozen_string_literal: true

require_relative "../lib/postgres_listener_dr_tail"

RSpec.describe PostgresListenerDrTail do
  let(:logger) { instance_double(Logger, info: nil, warn: nil) }
  let(:listener) { described_class.new("17", logger) }
  let(:mode_marker) { "/var/lib/postgresql/walg-tail/recovery_mode" }
  let(:target_marker) { "/var/lib/postgresql/walg-tail/.target_lsn" }

  describe "#initialize" do
    it "coerces the version to an integer" do
      expect(described_class.new("16", logger).instance_variable_get(:@version)).to eq(16)
    end
  end

  describe "#set?" do
    it "is true when the recovery_mode marker selects listener_dr_tail" do
      allow(File).to receive(:exist?).with(mode_marker).and_return(true)
      allow(File).to receive(:read).with(mode_marker).and_return("listener_dr_tail\n")
      expect(listener.set?).to be true
    end

    it "is false when the marker is absent" do
      allow(File).to receive(:exist?).with(mode_marker).and_return(false)
      expect(listener.set?).to be false
    end

    it "is false when the marker names a different mode" do
      allow(File).to receive(:exist?).with(mode_marker).and_return(true)
      allow(File).to receive(:read).with(mode_marker).and_return("default\n")
      expect(listener.set?).to be false
    end
  end

  describe "#recover" do
    it "runs enable + gate (caller guards on set?)" do
      expect(listener).to receive(:enable_dr_tail_restore)
      expect(listener).to receive(:wait_for_gate)
      listener.recover
    end
  end

  describe "#write_dr_tail_walg_config" do
    it "roots WALG_S3_PREFIX at <prefix>/dr-tail derived from wal-g.env" do
      expect(listener).to receive(:_run_command).with("sudo cat /etc/postgresql/wal-g.env").and_return("WALG_S3_PREFIX=s3://bkt\nAWS_REGION=us-west-2\n")
      expect(listener).to receive(:_run_command).with("sudo -u postgres tee /etc/postgresql/wal-g-dr-tail.env > /dev/null", stdin: "WALG_S3_PREFIX=s3://bkt/dr-tail\nAWS_REGION=us-west-2\n")
      listener.write_dr_tail_walg_config
    end

    it "roots WALG_GS_PREFIX at <prefix>/dr-tail on GCP" do
      expect(listener).to receive(:_run_command).with("sudo cat /etc/postgresql/wal-g.env").and_return("WALG_GS_PREFIX=gs://bkt\nGOOGLE_APPLICATION_CREDENTIALS=/etc/postgresql/gcs-sa-key.json\n")
      expect(listener).to receive(:_run_command).with("sudo -u postgres tee /etc/postgresql/wal-g-dr-tail.env > /dev/null", stdin: "WALG_GS_PREFIX=gs://bkt/dr-tail\nGOOGLE_APPLICATION_CREDENTIALS=/etc/postgresql/gcs-sa-key.json\n")
      listener.write_dr_tail_walg_config
    end
  end

  describe "#enable_dr_tail_restore" do
    let(:overlay) { "/etc/postgresql/17/main/conf.d/900-dr-restore.conf" }

    # Mocks _run_command, NOT r, so the real r runs. r rejects an interpolated
    # (non-frozen) command string, and mocking r itself skips that check: this
    # method shipped an interpolated string that passed a green suite and then
    # raised PotentialInsecurity on the data plane, failing every promote.
    it "derives the dr-tail config, writes the overlay and reloads" do
      expect(listener).to receive(:write_dr_tail_walg_config)
      expect(listener).to receive(:_run_command).with("sudo tee #{overlay} > /dev/null", stdin: "#{described_class::DR_TAIL_RESTORE_COMMAND}\n")
      expect(listener).to receive(:_run_command).with("sudo", "-u", "postgres", "psql", "-v", "ON_ERROR_STOP=1", "-tA", stdin: "SELECT pg_reload_conf()").and_return("t\n")
      listener.enable_dr_tail_restore
    end

    # psql exits 0 when pg_reload_conf() returns false, so the exit status alone
    # does not catch a reload that did not happen.
    it "fails when pg_reload_conf does not return true" do
      expect(listener).to receive(:write_dr_tail_walg_config)
      expect(listener).to receive(:_run_command).with("sudo tee #{overlay} > /dev/null", stdin: "#{described_class::DR_TAIL_RESTORE_COMMAND}\n")
      expect(listener).to receive(:_run_command).with("sudo", "-u", "postgres", "psql", "-v", "ON_ERROR_STOP=1", "-tA", stdin: "SELECT pg_reload_conf()").and_return("f\n")
      expect { listener.enable_dr_tail_restore }.to raise_error(RuntimeError, /pg_reload_conf returned "f"/)
    end
  end

  describe "#wait_for_gate" do
    it "drains to the floor read from the marker" do
      expect(listener).to receive(:read_marker_with_wait).with(target_marker, 30).and_return("0/6000000")
      expect(listener).to receive(:drain_replay_and_assert_floor).with("0/6000000", 120)
      listener.wait_for_gate
    end

    it "fails when the floor marker never appears" do
      expect(listener).to receive(:read_marker_with_wait).with(target_marker, 30).and_return(nil)
      expect { listener.wait_for_gate }.to raise_error(RuntimeError, /did not appear/)
    end
  end

  describe "#read_marker_with_wait" do
    it "returns the trimmed marker content" do
      allow(File).to receive(:exist?).with(target_marker).and_return(true)
      allow(File).to receive(:read).with(target_marker).and_return("0/6000000\n")
      expect(listener.read_marker_with_wait(target_marker, 30)).to eq("0/6000000")
    end

    it "returns nil after the timeout, having polled for the absent marker" do
      allow(listener).to receive(:sleep)
      allow(File).to receive(:exist?).with(target_marker).and_return(false)
      t0 = Time.now
      allow(Time).to receive(:now).and_return(t0, t0, t0 + 100)
      expect(listener.read_marker_with_wait(target_marker, 30)).to be_nil
    end

    it "keeps waiting when the marker exists but is still empty, then times out" do
      allow(listener).to receive(:sleep)
      allow(File).to receive(:exist?).with(target_marker).and_return(true)
      allow(File).to receive(:read).with(target_marker).and_return("  \n")
      t0 = Time.now
      allow(Time).to receive(:now).and_return(t0, t0, t0 + 100)
      expect(listener.read_marker_with_wait(target_marker, 30)).to be_nil
    end
  end

  describe "#drain_replay_and_assert_floor" do
    before { allow(listener).to receive(:sleep) }

    it "returns once replay reaches the floor" do
      allow(listener).to receive(:query_replay_lsn).and_return("0/6000000")
      allow(listener).to receive(:lsn_diff).with("0/6000000", "0/6000000").and_return(0)
      expect { listener.drain_replay_and_assert_floor("0/6000000", 120) }.not_to raise_error
    end

    it "keeps draining while replay advances (resetting the stall), then returns at the floor" do
      allow(listener).to receive(:query_replay_lsn).and_return("0/5000000", "0/6000000", "0/7000000")
      allow(listener).to receive(:lsn_diff).with("0/7000000", "0/5000000").and_return(33_554_432)
      allow(listener).to receive(:lsn_diff).with("0/7000000", "0/6000000").and_return(16_777_216)
      # progress since the previous poll -> the stall counter resets to 0.
      allow(listener).to receive(:lsn_diff).with("0/6000000", "0/5000000").and_return(16_777_216)
      allow(listener).to receive(:lsn_diff).with("0/7000000", "0/7000000").and_return(0)
      expect { listener.drain_replay_and_assert_floor("0/7000000", 120) }.not_to raise_error
    end

    it "returns RPO-safe when replay drains flat within the floor's segment" do
      allow(listener).to receive(:query_replay_lsn).and_return("0/5FFFFF0")
      allow(listener).to receive(:lsn_diff).with("0/6000000", "0/5FFFFF0").and_return(16)
      allow(listener).to receive(:lsn_diff).with("0/5FFFFF0", "0/5FFFFF0").and_return(0)
      allow(listener).to receive(:same_wal_segment?).with("0/5FFFFF0", "0/6000000").and_return(true)
      expect { listener.drain_replay_and_assert_floor("0/6000000", 120) }.not_to raise_error
    end

    it "fails when replay drains flat a full segment below the floor" do
      allow(listener).to receive(:query_replay_lsn).and_return("0/4000000")
      allow(listener).to receive(:lsn_diff).with("0/6000000", "0/4000000").and_return(33_554_432)
      allow(listener).to receive(:lsn_diff).with("0/4000000", "0/4000000").and_return(0)
      allow(listener).to receive(:same_wal_segment?).with("0/4000000", "0/6000000").and_return(false)
      expect { listener.drain_replay_and_assert_floor("0/6000000", 120) }.to raise_error(RuntimeError, /a full WAL segment below/)
    end

    it "fails on timeout when replay stays behind the floor" do
      allow(listener).to receive(:query_replay_lsn).and_return("0/4000000")
      allow(listener).to receive(:lsn_diff).with("0/6000000", "0/4000000").and_return(33_554_432)
      expect { listener.drain_replay_and_assert_floor("0/6000000", -1) }.to raise_error(RuntimeError, /still behind/)
    end
  end

  describe "#lsn_diff" do
    it "returns the byte delta without shelling out" do
      expect(listener).not_to receive(:_run_command)
      expect(listener.lsn_diff("0/6000000", "0/5000000")).to eq(16_777_216)
    end

    it "is negative when the candidate is behind the floor" do
      expect(listener.lsn_diff("0/5000000", "0/6000000")).to eq(-16_777_216)
    end
  end

  describe "#same_wal_segment?" do
    it "is true within the same 16 MiB segment and false across segments" do
      expect(listener.same_wal_segment?("0/0", "0/FFFFFF")).to be true
      expect(listener.same_wal_segment?("0/0", "0/1000000")).to be false
    end
  end

  describe "#lsn_to_bytes" do
    it "converts an X/Y pg_lsn to a byte offset" do
      expect(listener.lsn_to_bytes("1/2")).to eq((1 << 32) + 2)
    end

    it "names a malformed LSN instead of raising from Integer()" do
      expect { listener.lsn_to_bytes("") }.to raise_error(RuntimeError, /malformed LSN ""/)
    end
  end

  describe "#query_replay_lsn" do
    it "returns the replay LSN" do
      expect(listener).to receive(:_run_command).with("sudo", "-u", "postgres", "psql", "-v", "ON_ERROR_STOP=1", "-tA", stdin: "SELECT pg_last_wal_replay_lsn()").and_return("0/6000000\n")
      expect(listener.query_replay_lsn).to eq("0/6000000")
    end

    # ON_ERROR_STOP=1 plus the argv form makes every failure a nonzero exit that r
    # raises as CommandFail, so the check never depends on psql's wording. The real
    # message here is what PG 18 actually prints, which contains none of the
    # substrings the previous string-matching guard looked for.
    it "fails fast when postgres is not accepting connections" do
      expect(listener).to receive(:_run_command).and_raise(
        CommandFail.new("command failed", "", "psql: error: connection to server on socket \"/var/run/postgresql/.s.PGSQL.5432\" failed: No such file or directory"),
      )
      expect { listener.query_replay_lsn }.to raise_error(RuntimeError, /not accepting connections/)
    end

    it "fails fast when postgres answers NULL" do
      expect(listener).to receive(:_run_command).and_return("\n")
      expect { listener.query_replay_lsn }.to raise_error(RuntimeError, /is NULL \(server not in recovery\)/)
    end
  end
end
