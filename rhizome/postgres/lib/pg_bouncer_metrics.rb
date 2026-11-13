# frozen_string_literal: true

require "csv"
require "fileutils"
require_relative "../../common/lib/util"
require_relative "pg_bouncer_setup"

# Sums the pool state of every pgbouncer instance into one textfile,
# since so_reuseport spreads clients across them and each sees only its share.
class PgBouncerMetrics
  ADMIN_DATABASE = "pgbouncer"
  # The admin console's own pool, and auth_query's pool for auth_dbname.
  INTERNAL_DATABASES = [ADMIN_DATABASE, "ubi_admin"].freeze
  POOL_CLIENT_STATES = %w[active waiting].freeze
  POOL_SERVER_STATES = %w[active idle used tested login].freeze
  SHOW_COMMANDS = %w[POOLS CONFIG].freeze
  # A control character that no SHOW output contains.
  SECTION_BREAK = "\x1e"
  TIMEOUT_SECONDS = 3

  def initialize(num_instances, socket_dir: PgBouncerSetup::SOCKET_DIR, metric_dir: "/var/lib/node_exporter")
    @peer_ids = (1..num_instances).to_a
    @socket_dir = socket_dir
    @metric_path = "#{metric_dir}/pgbouncer.prom"
  end

  # An instance that does not answer is exported as down; only an unexpected
  # error fails the run.
  def run
    written = false
    safe_write_to_file(@metric_path, render(collect_all), perm: 0o644)
    written = true
  ensure
    # Also on SignalException, as when systemd stops a run at TimeoutStartSec:
    # node_exporter would otherwise serve the last good values indefinitely.
    FileUtils.rm_f(@metric_path) unless written
  end

  private

  # Probing every instance at once bounds a run at TIMEOUT_SECONDS.
  def collect_all
    threads = @peer_ids.to_h do |peer_id|
      thread = Thread.new do
        # Thread#value re-raises in the calling thread, so the default report would print twice.
        Thread.current.report_on_exception = false
        collect(peer_id)
      end
      [peer_id, thread]
    end
    threads.to_h do |peer_id, thread|
      [peer_id, thread.value]
    rescue CommandFail => e
      # psql and timeout(1) both explain their own failures; silence means the deadline fired.
      warn "pgbouncer on port #{port(peer_id)} did not answer#{e.stderr.empty? ? " within #{TIMEOUT_SECONDS}s" : ": #{e.stderr}"}"
      [peer_id, nil]
    end
  end

  def port(peer_id)
    PgBouncerSetup::PORT_BASE + peer_id
  end

  def collect(peer_id)
    pools, config = show_all(port(peer_id))
    {
      pools: pools.reject { |row| INTERNAL_DATABASES.include?(row["database"]) },
      max_client_conn: Integer(config.to_h { |row| [row["key"], row["value"]] }.fetch("max_client_conn"), 10),
    }
  end

  # One session per instance, bounded as a whole, so a run takes at most
  # TIMEOUT_SECONDS per instance. The admin console only speaks the simple
  # query protocol, so each SHOW is its own -c.
  def show_all(port)
    commands = SHOW_COMMANDS.flat_map { |command| ["-c", "SHOW #{command}", "-c", "\\echo #{SECTION_BREAK}"] }
    output = r("timeout", TIMEOUT_SECONDS.to_s, "psql", "-h", @socket_dir, "-p", port.to_s, "-d", ADMIN_DATABASE, "-X", "-q", "--csv", "-v", "ON_ERROR_STOP=1", *commands)
    sections = output.split("#{SECTION_BREAK}\n")
    fail "expected #{SHOW_COMMANDS.size} result sets from port #{port}, got #{sections.size}" unless sections.size == SHOW_COMMANDS.size
    sections.map { |section| CSV.parse(section, headers: true).map(&:to_h) }
  end

  def render(instances)
    up = instances.compact
    pools = up.values.flat_map { |data| data[:pools] }
    lines = []

    gauge(lines, "pgbouncer_instance_up", "1 if the pgbouncer instance answered its admin console, by peer_id",
      instances.map { |peer_id, data| [{peer_id: peer_id}, data ? 1 : 0] })
    gauge(lines, "pgbouncer_instance_client_connections", "Client connections on each pgbouncer instance, for spotting imbalance",
      up.map { |peer_id, data| [{peer_id: peer_id}, data[:pools].sum { |pool| client_count(pool) }] })
    return lines.join if up.empty?

    gauge(lines, "pgbouncer_client_connections", "Client connections across all instances; active includes idle clients, waiting have queries queued for a server",
      POOL_CLIENT_STATES.map { |state| [{state: state}, sum_column(pools, "cl_#{state}")] })
    gauge(lines, "pgbouncer_server_connections", "Server connections across all instances, by state",
      POOL_SERVER_STATES.map { |state| [{state: state}, sum_column(pools, "sv_#{state}")] })
    gauge(lines, "pgbouncer_max_client_connections", "Sum of max_client_conn over the instances that answered",
      [[{}, up.values.sum { |data| data[:max_client_conn] }]])
    gauge(lines, "pgbouncer_max_client_wait_seconds", "How long the oldest queued client has waited for a server connection",
      [[{}, pools.map { |pool| Integer(pool.fetch("maxwait"), 10) + Integer(pool.fetch("maxwait_us"), 10) / 1_000_000.0 }.max || 0]])
    lines.join
  end

  def client_count(pool)
    POOL_CLIENT_STATES.sum { |state| Integer(pool.fetch("cl_#{state}"), 10) }
  end

  def sum_column(rows, column)
    rows.sum { |row| Integer(row.fetch(column), 10) }
  end

  def gauge(lines, name, help, samples)
    lines << "# HELP #{name} #{help}\n"
    lines << "# TYPE #{name} gauge\n"
    samples.each do |labels, value|
      label_text = labels.empty? ? "" : "{#{labels.map { |k, v| %(#{k}="#{v}") }.join(",")}}"
      lines << "#{name}#{label_text} #{value}\n"
    end
  end
end
