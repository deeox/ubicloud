# frozen_string_literal: true

require "timeout"
require "tmpdir"
require_relative "../lib/pg_bouncer_metrics"

RSpec.describe PgBouncerMetrics do
  let(:tmp) { Dir.mktmpdir }
  let(:metrics) { described_class.new(2, socket_dir: "/tmp", metric_dir: tmp) }
  let(:metric_path) { File.join(tmp, "pgbouncer.prom") }

  let(:pools_header) { "database,user,cl_active,cl_waiting,cl_active_cancel_req,cl_waiting_cancel_req,sv_active,sv_active_cancel,sv_being_canceled,sv_idle,sv_used,sv_tested,sv_login,maxwait,maxwait_us,pool_mode,load_balance_hosts\n" }
  let(:config) { "key,value,default,changeable\nlisten_port,6432,6432,no\nmax_client_conn,2500,100,yes\n" }

  after { FileUtils.rm_rf(tmp) }

  def expect_session(port, &implementation)
    expect(metrics).to receive(:_run_command).with("timeout", "3", "psql", "-h", "/tmp", "-p", port.to_s, "-d", "pgbouncer", "-X", "-q", "--csv", "-v", "ON_ERROR_STOP=1",
      "-c", "SHOW POOLS", "-c", "\\echo \x1e", "-c", "SHOW CONFIG", "-c", "\\echo \x1e", &implementation)
  end

  def session_output(pools:, config: self.config)
    [pools_header + pools, config].map { |section| "#{section}\x1e\n" }.join
  end

  def expect_instance(port, pools:, config: self.config)
    expect_session(port).and_return(session_output(pools: pools, config: config))
  end

  def metric_lines
    File.read(metric_path).lines.reject { |line| line.start_with?("#") }.map(&:chomp)
  end

  it "sums pools across instances, leaving out the admin console's and auth_query's pools" do
    expect_instance(50001,
      pools: "app,alice,3,2,0,0,4,0,0,1,0,0,0,1,500000,transaction,\npgbouncer,pgbouncer,1,0,0,0,0,0,0,0,0,0,0,0,0,statement,\nubi_admin,pgbouncer,0,0,0,0,0,0,0,1,0,0,0,9,0,transaction,\n")
    expect_instance(50002,
      pools: "app,alice,1,0,0,0,2,0,0,3,1,0,1,2,250000,transaction,\n")

    expect(metrics.run).to be(true)
    expect(metric_lines).to eq([
      %(pgbouncer_instance_up{peer_id="1"} 1),
      %(pgbouncer_instance_up{peer_id="2"} 1),
      %(pgbouncer_instance_client_connections{peer_id="1"} 5),
      %(pgbouncer_instance_client_connections{peer_id="2"} 1),
      %(pgbouncer_client_connections{state="active"} 4),
      %(pgbouncer_client_connections{state="waiting"} 2),
      %(pgbouncer_server_connections{state="active"} 6),
      %(pgbouncer_server_connections{state="idle"} 4),
      %(pgbouncer_server_connections{state="used"} 1),
      %(pgbouncer_server_connections{state="tested"} 0),
      %(pgbouncer_server_connections{state="login"} 1),
      "pgbouncer_max_client_connections 5000",
      "pgbouncer_max_client_wait_seconds 2.25",
    ])
    expect(File.stat(metric_path).mode & 0o777).to eq(0o644)
  end

  it "probes every instance at once" do
    second_started = Queue.new
    expect_session(50001) do
      Timeout.timeout(2) { second_started.pop }
      session_output(pools: "")
    end
    expect_session(50002) do
      second_started << true
      session_output(pools: "")
    end

    expect(metrics.run).to be(true)
    expect(metric_lines).to include(%(pgbouncer_instance_up{peer_id="1"} 1), %(pgbouncer_instance_up{peer_id="2"} 1))
  end

  it "reports no wait when instances have no pools" do
    expect_instance(50001, pools: "")
    expect_instance(50002, pools: "")

    expect(metrics.run).to be(true)
    expect(metric_lines).to include(
      %(pgbouncer_client_connections{state="waiting"} 0),
      "pgbouncer_max_client_wait_seconds 0",
    )
  end

  it "marks an instance that does not answer as down and sums only the others" do
    expect_session(50001).and_raise(CommandFail.new("command failed", "", "psql: error: connection to server on socket \"/tmp/.s.PGSQL.50001\" failed\n"))
    expect_instance(50002, pools: "app,alice,1,0,0,0,2,0,0,3,1,0,1,0,0,transaction,\n")

    expect { expect(metrics.run).to be(true) }.to output("pgbouncer on port 50001 did not answer: psql: error: connection to server on socket \"/tmp/.s.PGSQL.50001\" failed\n").to_stderr
    expect(metric_lines).to include(
      %(pgbouncer_instance_up{peer_id="1"} 0),
      %(pgbouncer_instance_up{peer_id="2"} 1),
      %(pgbouncer_client_connections{state="active"} 1),
      "pgbouncer_max_client_connections 2500",
    )
  end

  it "removes the last good file and re-raises when SHOW CONFIG lacks max_client_conn" do
    File.write(metric_path, "pgbouncer_instance_up{peer_id=\"1\"} 1\n")
    expect_instance(50001, pools: "", config: "key,value,default,changeable\nlisten_port,6432,6432,no\n")

    expect { metrics.run }.to raise_error(KeyError, /max_client_conn/)
    expect(File).not_to exist(metric_path)
  end

  it "removes the last good file and re-raises when a session returns the wrong number of result sets" do
    File.write(metric_path, "pgbouncer_instance_up{peer_id=\"1\"} 1\n")
    expect_session(50001).and_return("#{pools_header}\x1e\n")

    expect { metrics.run }.to raise_error(RuntimeError, "expected 2 result sets from port 50001, got 1")
    expect(File).not_to exist(metric_path)
  end

  it "removes the last good file when the run is stopped by a signal" do
    File.write(metric_path, "pgbouncer_instance_up{peer_id=\"1\"} 1\n")
    expect_session(50001).and_raise(SignalException.new("TERM"))

    expect { metrics.run }.to raise_error(SignalException)
    expect(File).not_to exist(metric_path)
  end

  it "writes only the instance health when no instance answers" do
    timed_out = CommandFail.new("command failed: timeout 3 psql", "", "")
    expect_session(50001).and_raise(timed_out)
    expect_session(50002).and_raise(timed_out)

    expect { expect(metrics.run).to be(true) }.to output("pgbouncer on port 50001 did not answer within 3s\npgbouncer on port 50002 did not answer within 3s\n").to_stderr
    expect(metric_lines).to eq([
      %(pgbouncer_instance_up{peer_id="1"} 0),
      %(pgbouncer_instance_up{peer_id="2"} 0),
    ])
  end
end
