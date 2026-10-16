# frozen_string_literal: true

require_relative "../../spec_helper"

RSpec.describe WalListener::ClusterClient do
  let(:ca_pem) {
    Util.create_root_certificate(common_name: "Test EKS CA", duration: 60 * 60 * 24 * 365).first
  }
  let(:client) {
    described_class.new(endpoint: "https://eks.example.com", ca_pem:, token: "tok")
  }
  # kubeclient defines entity methods (create_secret, get_wal_listener, ...)
  # dynamically, so verified doubles can't see them; use plain doubles.
  let(:core) { double("core_client") } # rubocop:disable RSpec/VerifiedDoubles
  let(:crd) { double("crd_client") } # rubocop:disable RSpec/VerifiedDoubles

  before do
    allow(client).to receive_messages(core_client: core, crd_client: crd)
  end

  describe "#apply_wal_listener" do
    it "creates the custom resource" do
      expect(crd).to receive(:create_wal_listener) do |res|
        expect(res[:kind]).to eq("WalListener")
        expect(res[:metadata][:name]).to eq("pgtest-receiver")
        expect(res[:spec][:primary][:host]).to eq("1.2.3.4")
      end
      client.apply_wal_listener(name: "pgtest-receiver", spec: {primary: {host: "1.2.3.4"}})
    end

    it "updates on 409 conflict" do
      err = Kubeclient::HttpError.new(409, "exists", nil)
      expect(crd).to receive(:create_wal_listener).and_raise(err)
      expect(crd).to receive(:merge_patch_wal_listener)
      client.apply_wal_listener(name: "pgtest-receiver", spec: {})
    end

    it "re-raises non-conflict errors" do
      err = Kubeclient::HttpError.new(500, "boom", nil)
      expect(crd).to receive(:create_wal_listener).and_raise(err)
      expect { client.apply_wal_listener(name: "x", spec: {}) }.to raise_error(Kubeclient::HttpError)
    end
  end

  describe "#get_wal_listener" do
    it "returns the resource" do
      res = Kubeclient::Resource.new(metadata: {name: "x"})
      expect(crd).to receive(:get_wal_listener).with("x", "wal-listeners").and_return(res)
      expect(client.get_wal_listener("x")).to eq(res)
    end

    it "returns nil when not found" do
      expect(crd).to receive(:get_wal_listener).and_raise(Kubeclient::ResourceNotFoundError.new(404, "nf", nil))
      expect(client.get_wal_listener("x")).to be_nil
    end
  end

  describe "#inject_failure_restart_wal_listener" do
    it "merge-patches the restart nonce into the object store params" do
      expect(crd).to receive(:merge_patch_wal_listener)
        .with("x", {spec: {objectStore: {params: {"WAL_LISTENER_RESTART_NONCE" => "123"}}}}, "wal-listeners")
      client.inject_failure_restart_wal_listener("x", "123")
    end
  end

  describe "#inject_failure_delete_pod" do
    it "deletes the pod with no grace period" do
      expect(core).to receive(:delete_pod) do |name, namespace, delete_options:|
        expect([name, namespace]).to eq(["p", "wal-listeners"])
        expect(delete_options.to_h).to eq(apiVersion: "v1", kind: "DeleteOptions", gracePeriodSeconds: 0)
      end
      client.inject_failure_delete_pod("p")
    end

    it "swallows not found" do
      expect(core).to receive(:delete_pod).and_raise(Kubeclient::ResourceNotFoundError.new(404, "nf", nil))
      expect(client.inject_failure_delete_pod("p")).to be_nil
    end
  end

  describe "#delete_wal_listener" do
    it "deletes the resource" do
      expect(crd).to receive(:delete_wal_listener).with("x", "wal-listeners")
      client.delete_wal_listener("x")
    end

    it "swallows not found" do
      expect(crd).to receive(:delete_wal_listener).and_raise(Kubeclient::ResourceNotFoundError.new(404, "nf", nil))
      expect { client.delete_wal_listener("x") }.not_to raise_error
    end
  end

  describe "#apply_secret" do
    it "creates a Secret with stringData" do
      expect(core).to receive(:create_secret) do |res|
        expect(res[:kind]).to eq("Secret")
        expect(res[:stringData][:"client.crt"]).to eq("PEM")
      end
      client.apply_secret(name: "s", string_data: {"client.crt": "PEM"})
    end
  end

  describe "#delete_secret" do
    it "deletes the Secret" do
      expect(core).to receive(:delete_secret).with("s", "wal-listeners")
      client.delete_secret("s")
    end

    it "swallows not found" do
      expect(core).to receive(:delete_secret).and_raise(Kubeclient::ResourceNotFoundError.new(404, "nf", nil))
      expect { client.delete_secret("s") }.not_to raise_error
    end
  end

  describe "client construction" do
    it "builds core and crd clients with a cert store" do
      real = described_class.new(endpoint: "https://eks.example.com", ca_pem:, token: "tok")
      expect(real.send(:core_client)).to be_a(Kubeclient::Client)
      expect(real.send(:crd_client)).to be_a(Kubeclient::Client)
    end

    # kubeclient overwrites DEFAULT_SSL_OPTIONS with whatever hash it is given
    # rather than merging, so a partial hash leaves verify_ssl nil. It then
    # always puts the key in the rest-client options, and rest-client reads a
    # present-but-nil verify_ssl as VERIFY_NONE (only an absent key defaults to
    # VERIFY_PEER). Assert the value handed to rest-client, which is where the
    # nil would show up; a present truthy value passes through unchanged.
    it "verifies the server certificate on both clients" do
      real = described_class.new(endpoint: "https://eks.example.com", ca_pem:, token: "tok")

      [:core_client, :crd_client].each do |client_method|
        options = real.send(client_method).send(:create_rest_client, "/api/v1").options

        expect(options[:verify_ssl]).to eq(OpenSSL::SSL::VERIFY_PEER)
        expect(options[:ssl_cert_store]).to be_a(OpenSSL::X509::Store)
      end
    end

    it "trusts only the supplied cluster CA, not the system trust store" do
      real = described_class.new(endpoint: "https://eks.example.com", ca_pem:, token: "tok")
      store = real.send(:core_client).ssl_options[:cert_store]
      unrelated_ca = Util.create_root_certificate(common_name: "Unrelated CA", duration: 60 * 60).first

      expect(store.verify(OpenSSL::X509::Certificate.new(ca_pem))).to be true
      expect(store.verify(OpenSSL::X509::Certificate.new(unrelated_ca))).to be false
    end
  end
end
