# frozen_string_literal: true

require "open3"
require_relative "../../model/spec_helper"

RSpec.describe Prog::DnsZone::DnsServerVmMetricsNexus do
  subject(:prog) { described_class.new(root.bud(described_class, {"subject_id" => vm.id, "dns_server_id" => ds.id}, :wait_metrics)) }

  let(:project) { Project.create(name: "ubicloud-dns") }
  let(:ds) { DnsServer.create(name: "toruk") }
  let(:vm) { create_vm(project_id: project.id, name: "dns-vm") }
  let(:root) { Prog::DnsZone::DnsServerNexus.new(Prog::DnsZone::DnsServerNexus.assemble(ds)) }
  let(:sshable) { prog.sshable }
  let(:oidc_provider) {
    OidcProvider.create(
      display_name: "test-provider",
      url: "https://test-auth.example.com/",
      authorization_endpoint: "/authorize",
      token_endpoint: "/oauth/token",
      userinfo_endpoint: "/userinfo",
      jwks_uri: "https://test-auth.example.com/.well-known/jwks.json",
      client_id: "test-client-id",
      client_secret: "test-client-secret",
    )
  }

  before do
    allow(Config).to receive(:dns_otel_otlp_export_enabled).and_return(true)
    ds.add_vm(vm)
    Sshable.create_with_id(vm, unix_user: "ubi", host: "dns.test")
    OtelOtlpDestination.create_with_id(vm.location, otlp_data_endpoint: "https://otel.example.com:4317", otlp_arrow_endpoint: "https://otel.example.com:4317", logs_endpoint: "https://otel.example.com:4317", metrics_endpoint: "https://otel.example.com:4317", auth_audience: "https://otel.example.com:4317")
  end

  it "reconfigures under a warning deadline after a config change" do
    expect { prog.wait_metrics }.to hop("configure_metrics")
    expect(prog).to have_attributes(deadline_target: "wait_metrics", deadline_page: "warning")
    expect(Time.new(prog.deadline_at)).to be_within(5).of(Time.now + 15 * 60)
  end

  it "checks token refresh without reinstalling an unchanged stack" do
    expect(Config).to receive(:postgres_otel_otlp_export_jwt_oidc_provider_id).at_least(:once).and_return(oidc_provider.id)
    prog.metrics_config_digest = prog.desired_metrics_config_digest
    token_sshable = prog.vm.sshable
    expect(token_sshable).to receive(:_cmd).with("sudo test -f /home/otelcol/otlp-export.token && sudo cat /home/otelcol/otlp-export.token || true", log: false).and_return("")
    request = stub_request(:post, "https://test-auth.example.com/oauth/token")
      .with(body: hash_including("audience" => "https://otel.example.com:4317"))
      .to_return(status: 200, body: JSON.generate({"access_token" => "refreshed-token"}))
    expect(Excon).to receive(:post).with("https://test-auth.example.com/oauth/token", hash_including(connect_timeout: 10, read_timeout: 10, write_timeout: 10)).and_call_original
    expect(token_sshable).to receive(:write_file).with("/home/otelcol/otlp-export.token", "refreshed-token", user: "otelcol")
    expect(token_sshable).to receive(:_cmd).with("sudo chmod 600 /home/otelcol/otlp-export.token")
    expect(token_sshable).to receive(:_cmd).with("sudo systemctl reload otelcol-contrib || sudo systemctl restart otelcol-contrib")
    expect { prog.wait_metrics }.to nap(300)
    expect(request).to have_been_requested.once
  end

  it "does not write a token that is still fresh" do
    expect(Config).to receive(:postgres_otel_otlp_export_jwt_oidc_provider_id).at_least(:once).and_return(oidc_provider.id)
    prog.metrics_config_digest = prog.desired_metrics_config_digest
    now = Time.now.to_i
    token = JWT.encode({"iat" => now, "exp" => now + 3600}, nil, "none")
    expect(prog.vm.sshable).to receive(:_cmd).with("sudo test -f /home/otelcol/otlp-export.token && sudo cat /home/otelcol/otlp-export.token || true", log: false).once.and_return(token)
    expect(prog.vm.sshable).not_to receive(:write_file)
    2.times { expect { prog.wait_metrics }.to nap(300) }
    expect(prog.strand.stack.first["otel_token_jwt"]).to eq("iat" => now, "exp" => now + 3600)
  end

  it "stops the metrics worker when its VM is retired" do
    DB[:dns_servers_vms].where(dns_server_id: ds.id, vm_id: prog.vm.id).delete
    expect { prog.wait_metrics }.to exit({"msg" => "DNS metrics no longer needed"})
    expect { prog.configure_metrics }.to exit({"msg" => "DNS metrics no longer needed"})
  end

  it "stops the metrics worker when export is disabled" do
    expect(Config).to receive(:dns_otel_otlp_export_enabled).and_return(false)
    expect { prog.wait_metrics }.to exit({"msg" => "DNS metrics no longer needed"})
  end

  it "verifies every download in the install script" do
    expect(described_class::INSTALL_METRICS_SCRIPT).to include(
      'echo "$knot_exporter_sha256  $metrics_dir/knot-exporter.tar.gz" | sha256sum --check --strict -',
      'echo "$otelcol_sha256  $metrics_dir/otelcol-contrib.deb" | sha256sum --check --strict -',
      'echo "$node_exporter_sha256  $metrics_dir/node_exporter.tar.gz" | sha256sum --check --strict -',
    )
  end

  it "installs and configures the metrics stack" do
    expect(sshable).to receive(:_cmd).with(described_class::INSTALL_METRICS_SCRIPT).ordered
    expect(sshable).to receive(:write_file).with("/etc/systemd/system/node_exporter.service", %r{ExecStart=/usr/bin/node_exporter --web.listen-address=127.0.0.1:9100$})
    expect(sshable).to receive(:write_file).with("/etc/systemd/system/knot-exporter.service", %r{ExecStart=/usr/bin/knot-exporter -web-listen-addr 127.0.0.1 -web-listen-port 9433 -knot-socket-path /run/knot/knot.sock})
    expect(sshable).to receive(:_cmd).with("sudo mkdir -p /etc/systemd/system/otelcol-contrib.service.d")
    expect(sshable).to receive(:write_file).with("/etc/systemd/system/otelcol-contrib.service.d/override.conf", /User=otelcol/)
    expect(sshable).to receive(:_cmd).with("sudo systemctl daemon-reload")
    expect(sshable).to receive(:write_file).with("/home/otelcol/otel-config.yaml", described_class::OTEL_BASE_CONFIG, user: "otelcol")
    expect(sshable).to receive(:write_file).with("/home/otelcol/otel-config-override.yaml", anything, user: "otelcol") do |_, content, _|
      expect(content).to include("targets: ['localhost:9433']")
      expect(content).to include("targets: ['localhost:9100']")
      expect(content).to include("value: '#{ds.ubid}'")
      expect(content).to include("value: '#{prog.vm.ubid}'")
      expect(content).to include("endpoint: https://otel.example.com:4317")
      expect(content).not_to include("authenticator: bearertokenauth/otlp-export")
    end
    expect(sshable).to receive(:_cmd).with("sudo systemctl enable node_exporter knot-exporter otelcol-contrib")
    expect(sshable).to receive(:_cmd).with("sudo systemctl restart node_exporter knot-exporter otelcol-contrib").ordered

    expect { prog.configure_metrics }.to hop("wait_metrics")
    expect(prog.metrics_config_digest).to eq prog.desired_metrics_config_digest
  end

  context "when the OIDC provider is configured" do
    before do
      allow(Config).to receive_messages(
        postgres_otel_otlp_export_jwt_oidc_provider_id: oidc_provider.id,
        postgres_otel_otlp_export_additional_metadata_field: "token_metadata",
      )
      allow(sshable).to receive(:_cmd)
      allow(sshable).to receive(:write_file)
    end

    it "mints and writes the export token when the OIDC provider is configured" do
      stub_request(:post, "https://test-auth.example.com/oauth/token")
        .with(body: hash_including(
          "audience" => "https://otel.example.com:4317",
          "token_metadata" => JSON.generate({dns_server_id: ds.ubid, vm_id: prog.vm.ubid}),
        ))
        .to_return(status: 200, body: JSON.generate({"access_token" => "test-token"}))
      expect(Excon).to receive(:post).with("https://test-auth.example.com/oauth/token", hash_including(connect_timeout: 10, read_timeout: 10, write_timeout: 10)).and_call_original

      token_sshable = prog.vm.sshable
      expect(token_sshable).to receive(:write_file).with("/home/otelcol/otlp-export.token", "test-token", user: "otelcol")
      expect(token_sshable).to receive(:_cmd).with("sudo chmod 600 /home/otelcol/otlp-export.token")
      expect(token_sshable).to receive(:_cmd).with("sudo systemctl reload otelcol-contrib || sudo systemctl restart otelcol-contrib")
      refresh_frame(prog, new_values: {"otel_token_jwt" => {"iat" => 1, "exp" => 2}})

      expect { prog.configure_metrics }.to hop("wait_metrics")
      expect(prog.strand.stack.first["otel_token_jwt"]).to be_nil
    end

    it "includes exporter auth when the OIDC provider is configured" do
      content = prog.otel_config_override
      expect(content).to include("auth:\n      authenticator: bearertokenauth/otlp-export")
    end
  end

  it "checks Knot health locally and exports it with the DNS VM identity" do
    AssignedVmAddress.create(dst_vm_id: prog.vm.id, ip: "192.0.2.1/32")
    config = YAML.safe_load(prog.otel_config_override)

    expect(config.dig("receivers", "httpcheck/knot_health")).to eq(
      "collection_interval" => "30s",
      "targets" => [{"endpoint" => "http://127.0.0.1:9433/health", "method" => "GET", "timeout" => "5s"}],
    )
    expect(config.dig("service", "pipelines", "metrics")).to eq(
      "receivers" => ["httpcheck/knot_health", "prometheus/knot", "prometheus/node"],
      "processors" => ["transform/knot_health", "resource/datagres", "resourcedetection/cloud", "resource/ubiMetadata"],
      "exporters" => ["otlp/export_metrics"],
    )
    expect(config.dig("processors", "resource/ubiMetadata", "attributes")).to include(
      {"key" => "ubi.dns_server_ubid", "value" => ds.ubid, "action" => "upsert"},
      {"key" => "ubi.vm_ubid", "value" => prog.vm.ubid, "action" => "upsert"},
      {"key" => "ubi.dns_server_ip", "value" => "192.0.2.1", "action" => "upsert"},
      {"key" => "ubi.location", "value" => prog.vm.location.name, "action" => "upsert"},
    )
  end

  it "removes the changing HTTP status-code label only from health status metrics" do
    config = YAML.safe_load(prog.otel_config_override)

    expect(config.dig("processors", "transform/knot_health", "metric_statements")).to eq([
      {"context" => "datapoint", "statements" => ['delete_key(attributes, "http.status_code") where metric.name == "httpcheck.status"']},
    ])
  end

  it "uses the gcp resource detector for gcp locations" do
    prog.vm.location.update(provider: "gcp")

    content = prog.otel_config_override
    expect(content).to include("- gcp")
    expect(content).not_to include("- ec2")
  end

  it "uses the ec2 resource detector otherwise" do
    content = prog.otel_config_override
    expect(content).to include("- ec2")
  end

  it "generates a valid otelcol-contrib config" do
    Dir.mktmpdir("dns-otel-config-validate") do |tmpdir|
      config_flags = [described_class::OTEL_BASE_CONFIG, prog.otel_config_override].each_with_index.map do |content, index|
        file = File.join(tmpdir, "otel-config-#{index}.yaml")
        File.write(file, content)
        "--config=#{file}"
      end

      stdout, stderr, status = Open3.capture3("otelcol-contrib", "validate", *config_flags)
      expect(status.success?).to be(true), "otelcol-contrib validate failed:\nstdout: #{stdout}\nstderr: #{stderr}"
    end
  end
end
