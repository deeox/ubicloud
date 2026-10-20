# frozen_string_literal: true

require "tmpdir"
require_relative "../lib/pg_sample"

RSpec.describe PgSample do
  let(:tmp) { Dir.mktmpdir }
  let(:spool_dir) { File.join(tmp, "spool").tap { |dir| Dir.mkdir(dir) } }
  let(:metric_dir) { File.join(tmp, "metrics").tap { |dir| Dir.mkdir(dir) } }
  let(:sample) { described_class.new("pg_blocking", spool_dir: spool_dir, metric_dir: metric_dir) }
  let(:now) { Time.at(1_792_098_693, 940_234, :usec) }
  let(:now_us) { 1_792_098_693_940_234 }
  let(:metric_path) { File.join(metric_dir, "pg_sample_pg_blocking.prom") }
  let(:sql) { File.read(File.expand_path("../samples/pg_blocking.sql", __dir__)) }

  before { allow(Time).to receive(:now).and_return(now) }

  after { FileUtils.rm_rf(tmp) }

  def expect_query
    expect(sample).to receive(:_run_command).with("psql", "-d", "ubi_admin", "-q", "-t", "-A", "-X", "-c", "SELECT row_to_json(s) FROM (#{sql}) s")
  end

  def spool_files
    Dir.children(spool_dir).sort
  end

  it "spools the sample's rows and records the success time" do
    expect_query.and_return(%({"sampled_at":"a"}\n{"sampled_at":"b"}\n))
    expect(sample.run).to be(true)
    expect(spool_files).to eq(["#{now_us}.json"])
    expect(File.read(File.join(spool_dir, "#{now_us}.json"))).to eq(%({"sampled_at":"a"}\n{"sampled_at":"b"}\n))
    expect(File.read(metric_path)).to end_with(%(pg_sample_last_success_timestamp_seconds{sample="pg_blocking"} 1792098693\n))
    expect(File.stat(metric_path).mode & 0o777).to eq(0o644)
  end

  it "records the success time without spooling a file when nothing is blocked" do
    expect_query.and_return("")
    expect(sample.run).to be(true)
    expect(spool_files).to be_empty
    expect(File).to exist(metric_path)
  end

  it "prunes spool and leftover temporary files older than an hour" do
    expired = now_us - described_class::RETENTION_US - 1
    kept = now_us - described_class::RETENTION_US
    ["#{expired}.json", "#{expired}.json.tmp", "#{kept}.json", "#{kept}.json.tmp"].each { |file| File.write(File.join(spool_dir, file), "") }
    expect_query.and_return("")
    sample.run
    expect(spool_files).to eq(["#{kept}.json", "#{kept}.json.tmp"])
  end

  it "prints only psql's error and writes nothing when the sample fails" do
    expect_query.and_raise(CommandFail.new("command failed", "", "ERROR:  canceling statement due to statement timeout\n"))
    expect { expect(sample.run).to be(false) }.to output("ERROR:  canceling statement due to statement timeout\n").to_stderr
    expect(spool_files).to be_empty
    expect(File).not_to exist(metric_path)
  end
end
