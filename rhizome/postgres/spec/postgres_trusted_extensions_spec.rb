# frozen_string_literal: true

require_relative "../lib/postgres_trusted_extensions"
require "tmpdir"

RSpec.describe PostgresTrustedExtensions do
  let(:dir) { Dir.mktmpdir }
  let(:pgaudit_control) {
    <<~CONTROL
      # pgaudit extension
      comment = 'provides auditing functionality'
      default_version = '17.0'
      module_pathname = '$libdir/pgaudit'
      relocatable = true
      superuser = true
    CONTROL
  }

  after { FileUtils.remove_entry(dir) }

  def write(name, content)
    File.write(File.join(dir, name), content)
  end

  def read(name)
    File.read(File.join(dir, name))
  end

  def configure_hash(user_preload: nil, service_preload: "'pg_cron,pg_stat_statements'")
    user_config = user_preload ? {"shared_preload_libraries" => user_preload} : {}
    {"user_config" => user_config, "configs" => {"shared_preload_libraries" => service_preload}}
  end

  it "allows only pg_cron, pg_stat_statements, pgaudit and timescaledb" do
    expect(described_class::ALLOWLIST).to eq(["pg_cron", "pg_stat_statements", "pgaudit", "timescaledb"])
  end

  describe ".apply" do
    it "adds trusted = true and keeps superuser = true when pgaudit is preloaded" do
      write("pgaudit.control", pgaudit_control)
      described_class.apply(dir, configure_hash(user_preload: "pg_cron,pg_stat_statements,pgaudit"))

      expect(read("pgaudit.control")).to eq(pgaudit_control + "trusted = true\n")
      expect(File.stat(File.join(dir, "pgaudit.control")).mode & 0o777).to eq(0o644)
    end

    it "changes nothing on a second run" do
      write("pgaudit.control", pgaudit_control)
      described_class.apply(dir, configure_hash(user_preload: "pgaudit"))
      mtime = File.mtime(File.join(dir, "pgaudit.control"))
      expect(described_class).not_to receive(:safe_write_to_file)

      described_class.apply(dir, configure_hash(user_preload: "pgaudit"))
      expect(File.mtime(File.join(dir, "pgaudit.control"))).to eq(mtime)
    end

    it "marks the default preloaded extensions trusted" do
      write("pg_cron.control", "relocatable = false\nschema = pg_catalog\n")
      write("pg_stat_statements.control", "relocatable = true\n")
      described_class.apply(dir, configure_hash)

      expect(read("pg_cron.control")).to eq("relocatable = false\nschema = pg_catalog\ntrusted = true\n")
      expect(read("pg_stat_statements.control")).to eq("relocatable = true\ntrusted = true\n")
    end

    it "reads the preload list from the service config when the customer has not set one" do
      write("pgaudit.control", pgaudit_control)
      described_class.apply(dir, configure_hash(service_preload: "'pg_cron,pgaudit'"))

      expect(read("pgaudit.control")).to include("trusted = true\n")
    end

    it "leaves pgaudit alone when it is not preloaded" do
      write("pgaudit.control", pgaudit_control)
      described_class.apply(dir, configure_hash(user_preload: "pg_cron,pg_stat_statements"))

      expect(read("pgaudit.control")).to eq(pgaudit_control)
    end

    it "never touches an extension that is not on the allowlist" do
      write("plpython3u.control", "superuser = true\n")
      write("pgaudit.control", pgaudit_control)
      described_class.apply(dir, configure_hash(user_preload: "plpython3u,pgaudit"))

      expect(read("plpython3u.control")).to eq("superuser = true\n")
    end

    it "skips a preloaded extension that is not installed" do
      described_class.apply(dir, configure_hash(user_preload: "pgaudit"))

      expect(Dir.children(dir)).to be_empty
    end

    it "marks version-specific control files that set trusted or superuser" do
      write("pgaudit.control", pgaudit_control)
      write("pgaudit--1.7.control", "superuser = true\ntrusted = false\n")
      write("pgaudit--1.6.control", "requires = 'plpgsql'\n")
      described_class.apply(dir, configure_hash(user_preload: "pgaudit"))

      expect(read("pgaudit--1.7.control")).to eq("superuser = true\ntrusted = true\n")
      expect(read("pgaudit--1.6.control")).to eq("requires = 'plpgsql'\n")
    end
  end

  describe ".preloaded_libraries" do
    it "strips quotes, whitespace, paths and the .so suffix" do
      expect(described_class.preloaded_libraries(%('pg_cron, "$libdir/pgaudit.so"'))).to eq(["pg_cron", "pgaudit"])
    end

    it "handles a missing value" do
      expect(described_class.preloaded_libraries(nil)).to eq([])
    end
  end

  describe ".mark_trusted" do
    it "leaves a file that already has trusted = true unchanged" do
      content = "superuser = true\ntrusted = true\n"
      expect(described_class.mark_trusted(content)).to eq(content)
    end

    it "replaces trusted = false in place" do
      expect(described_class.mark_trusted("trusted = false\nsuperuser = true\n")).to eq("trusted = true\nsuperuser = true\n")
    end

    it "uncomments a commented-out trusted line" do
      expect(described_class.mark_trusted("superuser = true\n# trusted = true\n")).to eq("superuser = true\ntrusted = true\n")
    end

    it "keeps one trusted line when several are set" do
      expect(described_class.mark_trusted("trusted = false\nsuperuser = true\ntrusted = false\n")).to eq("trusted = true\nsuperuser = true\n")
    end

    it "prefers an active line over a commented one" do
      expect(described_class.mark_trusted("# trusted = true\ntrusted = false\n")).to eq("# trusted = true\ntrusted = true\n")
    end

    it "appends after a last line without a newline" do
      expect(described_class.mark_trusted("superuser = true")).to eq("superuser = true\ntrusted = true\n")
    end

    it "handles an empty file" do
      expect(described_class.mark_trusted("")).to eq("trusted = true\n")
    end
  end
end
