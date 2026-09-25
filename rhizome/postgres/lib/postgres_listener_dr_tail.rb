# frozen_string_literal: true

require_relative "../../common/lib/util"
require "logger"

# sync_wal_listener listener-mode recovery (data plane). Invoked by the promote script
# IFF the control plane set listener_dr_tail recovery for this promote -- i.e.
# the candidate must replay the wal-listener's un-archived tail from archive
# before it can safely fork the timeline.
#
# The control plane writes two markers into WALG_TAIL_DIR before invoking promote
# (prepare_promote -> arm_listener_dr_tail_recovery):
#   recovery_mode = "listener_dr_tail"  -- selects this flow
#   .target_lsn   = <recovery_floor>    -- the listener's HONEST durable frontier
#                                          (highest LSN whose bytes it fsync'd+ACKed)
#
# Flow:
# 1. Enable the dr-tail restore leg (recovery fetches the tail from <prefix>/dr-tail)
# 2. DRAIN replay to end-of-available-WAL,
# 3. ASSERT recovery reached the expected floor -- every acked commit is on disk.
# Postgres recovery stops at the last CRC-valid record and pg_promote forks the timeline there.
# fails if wal below the expected frontier is genuinely missing, to cause stuck failover over
# data loss.
class PostgresListenerDrTail
  WALG_TAIL_DIR = "/var/lib/postgresql/walg-tail"
  RECOVERY_MODE_MARKER = "recovery_mode"
  LISTENER_DR_TAIL = "listener_dr_tail"
  TARGET_LSN_MARKER = ".target_lsn"
  MARKER_WAIT_SECS = 30
  REPLAY_WAIT_SECS = 120
  # Consecutive flat replay polls (1s each) that mean replay has stopped
  DRAIN_STALL_POLLS = 5
  WAL_SEGMENT_BYTES = 16 * 1024 * 1024
  DR_TAIL_RESTORE_OVERLAY = "900-dr-restore.conf"
  # Archive-first, dr-tail-fallback restore_command. Prefix 900 to override default
  DR_TAIL_RESTORE_COMMAND = "restore_command = '/usr/bin/wal-g wal-fetch %f %p --config /etc/postgresql/wal-g.env 2>/dev/null || /usr/bin/wal-g wal-fetch %f %p --config /etc/postgresql/wal-g-dr-tail.env'"

  def initialize(version, logger)
    @version = Integer(version)
    @logger = logger
  end

  # True iff the control plane set listener_dr_tail recovery for this promote.
  def set?
    path = File.join(WALG_TAIL_DIR, RECOVERY_MODE_MARKER)
    File.exist?(path) && File.read(path).strip == LISTENER_DR_TAIL
  end

  # Run listener-mode recovery before pg_promote (the caller guards on set?).
  def recover
    enable_dr_tail_restore
    wait_for_gate
  end

  # Enable the dr-tail restore leg: derive the <prefix>/dr-tail wal-g config from the
  # local wal-g.env and write the conf.d/900-dr-restore.conf overlay + reload, so the
  # startup process's restore_command starts fetching the listener tail from archive
  # Idempotent.
  def enable_dr_tail_restore
    write_dr_tail_walg_config
    overlay = "/etc/postgresql/#{@version}/main/conf.d/#{DR_TAIL_RESTORE_OVERLAY}"
    # `overlay: overlay` written out in full: the data plane runs Ruby 3.0, which
    # has no value-omission shorthand (see rhizome/.rubocop.yml TargetRubyVersion).
    r "sudo tee :overlay > /dev/null", overlay: overlay, stdin: "#{DR_TAIL_RESTORE_COMMAND}\n"
    reloaded = r("sudo", "-u", "postgres", "psql", "-v", "ON_ERROR_STOP=1", "-tA", stdin: "SELECT pg_reload_conf()").strip
    fail "listener_dr_tail: pg_reload_conf returned #{reloaded.inspect}" unless reloaded == "t"
    @logger.info("listener_dr_tail: enabled dr-tail restore_command")
  end

  # Derive /etc/postgresql/wal-g-dr-tail.env from wal-g.env by rooting WALG_S3_PREFIX
  # at <prefix>/dr-tail (same creds, dr-tail lane). Written on the data plane only at
  # recovery time so steady-state standbys never carry it.
  def write_dr_tail_walg_config
    walg_env = r("sudo cat /etc/postgresql/wal-g.env")
    dr_tail_env = walg_env.gsub(/^(WALG_S3_PREFIX=.*)$/) { "#{$1}/dr-tail" }
    r "sudo -u postgres tee /etc/postgresql/wal-g-dr-tail.env > /dev/null", stdin: dr_tail_env
  end

  def wait_for_gate
    marker_path = File.join(WALG_TAIL_DIR, TARGET_LSN_MARKER)
    recovery_floor = read_marker_with_wait(marker_path, MARKER_WAIT_SECS)
    if recovery_floor.nil?
      fail "listener_dr_tail: marker #{marker_path} did not appear in #{MARKER_WAIT_SECS}s; refusing to promote"
    end
    drain_replay_and_assert_floor(recovery_floor, REPLAY_WAIT_SECS)
  end

  def read_marker_with_wait(marker_path, timeout_secs)
    deadline = Time.now + timeout_secs
    while Time.now < deadline
      if File.exist?(marker_path)
        content = File.read(marker_path).strip
        return content unless content.empty?
      end
      sleep 0.5
    end
    nil
  end

  # Drain Postgres recovery to end-of-available-WAL and assert it reached the
  # listener's durable frontier. Three outcomes:
  #   - replay >= recovery_floor: recovery caught up to/past the frontier -> promote.
  #   - replay DRAINED (flat DRAIN_STALL_POLLS) just below the frontier but in the
  #     SAME WAL segment: the frontier landed mid-record (a never-committed partial
  #     tail); the last complete record the safe recovery point -> promote.
  #   - replay DRAINED a full segment or more below the frontier: WAL below the
  #     frontier is MISSING (incomplete delivery) -> data-at-risk: fail (the
  #     promote script exits, the control plane keeps the promote blocked + pages).
  def drain_replay_and_assert_floor(recovery_floor, timeout_secs)
    @logger.info("listener_dr_tail: recovery_floor=#{recovery_floor}; draining replay to end-of-WAL...")
    deadline = Time.now + timeout_secs
    prev_replay = nil
    stall = 0
    loop do
      replay_lsn = query_replay_lsn
      if lsn_diff(recovery_floor, replay_lsn) <= 0
        @logger.info("listener_dr_tail: replay_lsn=#{replay_lsn} reached recovery_floor=#{recovery_floor}; proceeding with pg_promote")
        return
      end
      stall = (prev_replay && lsn_diff(replay_lsn, prev_replay) > 0) ? 0 : stall + 1
      prev_replay = replay_lsn

      if stall >= DRAIN_STALL_POLLS
        if same_wal_segment?(replay_lsn, recovery_floor)
          @logger.info("listener_dr_tail: replay drained at #{replay_lsn} (last complete record) within the frontier's segment of recovery_floor=#{recovery_floor}; RPO-safe, proceeding with pg_promote")
          return
        end
        fail "listener_dr_tail: replay drained at #{replay_lsn}, a full WAL segment below recovery_floor=#{recovery_floor} -- WAL below the frontier is missing (possible RPO>0)"
      end

      if Time.now >= deadline
        fail "listener_dr_tail: replay_lsn=#{replay_lsn} still behind recovery_floor=#{recovery_floor} after #{timeout_secs}s"
      end
      @logger.info("listener_dr_tail: replay_lsn=#{replay_lsn}, recovery_floor=#{recovery_floor}, draining (stall=#{stall})")
      sleep 1
    end
  end

  def lsn_diff(lsn_a, lsn_b)
    lsn_to_bytes(lsn_a) - lsn_to_bytes(lsn_b)
  end

  # True iff both LSNs fall in the same 16 MiB WAL segment. Pure LSN/segment
  # arithmetic (NOT WAL record parsing): "X/Y" hex -> byte offset -> segment index.
  def same_wal_segment?(lsn_a, lsn_b)
    lsn_to_bytes(lsn_a) / WAL_SEGMENT_BYTES == lsn_to_bytes(lsn_b) / WAL_SEGMENT_BYTES
  end

  def lsn_to_bytes(lsn)
    hi, lo = lsn.to_s.split("/")
    fail "listener_dr_tail: malformed LSN #{lsn.inspect}" unless lo
    (Integer(hi, 16) << 32) + Integer(lo, 16)
  end

  # Read replay LSN, failing FAST if postgres is not accepting connections.
  def query_replay_lsn
    lsn = r("sudo", "-u", "postgres", "psql", "-v", "ON_ERROR_STOP=1", "-tA", stdin: "SELECT pg_last_wal_replay_lsn()").strip
    fail "listener_dr_tail: pg_last_wal_replay_lsn() is NULL (server not in recovery); aborting promote" if lsn.empty?
    lsn
  rescue CommandFail => e
    fail "listener_dr_tail: postgres not accepting connections during replay wait; aborting promote (#{e})"
  end
end
