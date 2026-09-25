# frozen_string_literal: true

require_relative "../../spec_helper"

RSpec.describe WalListener::ControlClient do
  let(:material) { Util.create_root_certificate(common_name: "recv client", duration: 60 * 60) }
  let(:client_cert) { material.first }
  let(:client_key) { material.last }
  let(:server_ca) { Util.create_root_certificate(common_name: "recv server CA", duration: 60 * 60).first }
  let(:client) { described_class.new(endpoint: "recv.example.com:8444", client_cert:, client_key:, server_ca:) }
  let(:base) { "https://recv.example.com:8444" }

  describe "#initialize" do
    it "raises on a blank endpoint" do
      expect { described_class.new(endpoint: "", client_cert:, client_key:, server_ca:) }
        .to raise_error(described_class::Error, /blank listener control endpoint/)
    end

    it "defaults the control port when the endpoint omits one" do
      c = described_class.new(endpoint: "recv.example.com", client_cert:, client_key:, server_ca:)
      stub_request(:get, "https://recv.example.com:8444/v1/status").to_return(body: '{"lastAcceptedLsn":"0/9"}')
      expect(c.last_accepted_lsn).to eq("0/9")
    end

    # "host:" splits to a blank port, which is truthy: a plain .to_i would dial
    # port 0 and fail well away from the cause.
    it "defaults the control port when the endpoint has a trailing colon" do
      c = described_class.new(endpoint: "recv.example.com:", client_cert:, client_key:, server_ca:)
      stub_request(:get, "https://recv.example.com:8444/v1/status").to_return(body: '{"lastAcceptedLsn":"0/9"}')
      expect(c.last_accepted_lsn).to eq("0/9")
    end

    it "defaults the control port when the endpoint carries an explicit port 0" do
      c = described_class.new(endpoint: "recv.example.com:0", client_cert:, client_key:, server_ca:)
      stub_request(:get, "https://recv.example.com:8444/v1/status").to_return(body: '{"lastAcceptedLsn":"0/9"}')
      expect(c.last_accepted_lsn).to eq("0/9")
    end

    it "rejects a non-numeric port" do
      expect { described_class.new(endpoint: "recv.example.com:https", client_cert:, client_key:, server_ca:) }
        .to raise_error(ArgumentError, /invalid value for Integer/)
    end
  end

  describe "#last_accepted_lsn / #status" do
    it "GETs /v1/status and extracts lastAcceptedLsn" do
      stub_request(:get, "#{base}/v1/status").to_return(body: '{"lastAcceptedLsn":"0/ABCDEF0"}')
      expect(client.last_accepted_lsn).to eq("0/ABCDEF0")
    end
  end

  describe "#upload" do
    it "POSTs /v1/upload with fromLsn/toLsn and returns the parsed body" do
      stub_request(:post, "#{base}/v1/upload")
        .with(body: {fromLsn: "0/1", toLsn: "0/2"}.to_json)
        .to_return(body: '{"pushedThroughLsn":"0/2","segments":3}')
      expect(client.upload(from_lsn: "0/1", to_lsn: "0/2")).to eq({"pushedThroughLsn" => "0/2", "segments" => 3})
    end
  end

  describe "#connect" do
    it "POSTs /v1/connect with host and port" do
      stub_request(:post, "#{base}/v1/connect")
        .with(body: {host: "10.0.0.5", port: "5433"}.to_json)
        .to_return(body: '{"lastAcceptedLsn":"0/3"}')
      expect(client.connect(host: "10.0.0.5", port: 5433)).to eq({"lastAcceptedLsn" => "0/3"})
    end

    it "sends an empty port string when no port is given" do
      stub_request(:post, "#{base}/v1/connect").with(body: {host: "10.0.0.5", port: ""}.to_json).to_return(body: "{}")
      expect(client.connect(host: "10.0.0.5")).to eq({})
    end
  end

  describe "request handling" do
    it "returns {} for an empty 2xx body" do
      stub_request(:get, "#{base}/v1/status").to_return(status: 204, body: "")
      expect(client.status).to eq({})
    end

    it "raises Error on a non-2xx response" do
      stub_request(:get, "#{base}/v1/status").to_return(status: 500, body: "boom")
      expect { client.status }.to raise_error(described_class::Error, /HTTP 500/)
    end

    it "wraps transport failures in Error" do
      stub_request(:get, "#{base}/v1/status").to_raise(Errno::ECONNREFUSED)
      expect { client.status }.to raise_error(described_class::Error, /ECONNREFUSED/)
    end
  end

  describe "server CA handling" do
    # Skipping the bad certificate would leave an empty trust store and surface as an
    # opaque handshake failure instead, naming neither the bundle nor the cert.
    it "raises naming the bundle when a certificate does not parse" do
      bad_ca = "-----BEGIN CERTIFICATE-----\nnot-a-real-cert\n-----END CERTIFICATE-----"
      c = described_class.new(endpoint: "recv.example.com:8444", client_cert:, client_key:, server_ca: bad_ca)
      stub_request(:get, "#{base}/v1/status").to_return(body: '{"lastAcceptedLsn":"0/1"}')
      expect { c.last_accepted_lsn }.to raise_error(described_class::Error, /unparseable certificate/)
    end

    # nil is what PostgresResource#ca_certificates returns for a publicly signed
    # resource, which has no per-resource root CA at all.
    it "raises when the bundle is empty" do
      c = described_class.new(endpoint: "recv.example.com:8444", client_cert:, client_key:, server_ca: nil)
      stub_request(:get, "#{base}/v1/status").to_return(body: '{"lastAcceptedLsn":"0/1"}')
      expect { c.last_accepted_lsn }.to raise_error(described_class::Error, /CA bundle is empty/)
    end

    it "accepts a well-formed bundle" do
      stub_request(:get, "#{base}/v1/status").to_return(body: '{"lastAcceptedLsn":"0/1"}')
      expect(client.last_accepted_lsn).to eq("0/1")
    end
  end
end
