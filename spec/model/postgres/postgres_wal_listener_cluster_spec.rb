# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe PostgresWalListenerCluster do
  let(:location) {
    Location.create(name: "us-west-2", display_name: "display-name", ui_name: "ui-name", visible: true, provider: "aws")
  }

  let(:cell_role) { "arn:aws:iam::423535493707:role/ClickgresCellManagementAccessRole" }

  # The ARNs live in the AWS-only side table now, so the helper splits them out
  # rather than making every example know about two rows.
  def cluster(cluster_role_arn: nil, s3_principal_arn: nil, **overrides)
    row = described_class.create(cluster_name: "row-cluster", **overrides) { it.id = location.id }
    if cluster_role_arn || s3_principal_arn
      PostgresWalListenerClusterAws.create(cluster_role_arn:, s3_principal_arn:) { it.id = location.id }
    end
    row
  end

  # Static credentials do no I/O, so specs that exercise real minting can use them.
  def aws_credential
    LocationCredentialAws.create_with_id(location.id, access_key: "AKIAEXAMPLEKEYID1234", secret_key: "wJalrXUtnFEMI-secret-material")
  end

  def static_credentials
    Aws::Credentials.new("AKIAASSUMEDROLEKEY12", "assumed-role-secret-material")
  end

  # #client parses ca_pem into a cert store, so discovery can no longer be observed
  # with a placeholder string.
  def real_ca
    @real_ca ||= Util.create_root_certificate(common_name: "eks ca", duration: 60 * 60).first
  end

  def stub_eks(endpoint: "https://discovered.eks.amazonaws.com", ca_pem: "-----BEGIN CERTIFICATE-----\ndiscovered\n-----END CERTIFICATE-----\n")
    eks = Aws::EKS::Client.new(stub_responses: true, region: "us-west-2")
    eks.stub_responses(:describe_cluster, {
      cluster: {endpoint:, certificate_authority: {data: Base64.strict_encode64(ca_pem)}},
    })
    allow(Aws::EKS::Client).to receive(:new).and_return(eks)
    eks
  end

  # The token is a base64url-encoded presigned STS URL behind a "k8s-aws-v1." prefix.
  def decode(token)
    payload = token.delete_prefix("k8s-aws-v1.")
    Base64.urlsafe_decode64(payload + ("=" * ((4 - payload.length % 4) % 4)))
  end

  before do
    # Process-lifetime caches: clear so examples cannot see each other's lookups.
    described_class::DESCRIPTION_CACHE.clear
    PostgresWalListenerCluster::Aws::CREDENTIALS_CACHE.clear
  end

  describe "cluster credentials" do
    it "assumes cluster_role_arn for both discovery and minting when set" do
      expect(Aws::AssumeRoleCredentials).to receive(:new)
        .with(role_arn: cell_role, role_session_name: Config.aws_role_session_name)
        .at_least(:once).and_return(static_credentials)
      stub_eks(ca_pem: real_ca)
      row = cluster(cluster_role_arn: cell_role)

      # Discovery and minting are the two operations that need the cluster's account.
      expect(row.client).to be_a(WalListener::ClusterClient)
      expect(row.cluster_client_token).to start_with("k8s-aws-v1.")
    end

    it "builds the EKS client in the cluster's region with those credentials" do
      creds = static_credentials
      allow(Aws::AssumeRoleCredentials).to receive(:new).and_return(creds)
      eks = Aws::EKS::Client.new(stub_responses: true, region: "us-west-2")
      eks.stub_responses(:describe_cluster, {cluster: {endpoint: "https://e", certificate_authority: {data: Base64.strict_encode64(real_ca)}}})
      expect(Aws::EKS::Client).to receive(:new).with(region: "us-west-2", credentials: creds).and_return(eks)

      expect(cluster(cluster_role_arn: cell_role).client).to be_a(WalListener::ClusterClient)
    end

    # The documented "omit cluster_role_arn where the two coincide" case. It still
    # goes through the cache: this resolves on every strand tick, and building
    # Aws::AssumeRoleCredentials issues an STS AssumeRole from its constructor.
    it "assumes the location's own role when cluster_role_arn is nil" do
      location_role = "arn:aws:iam::1:role/location-role"
      LocationCredentialAws.create_with_id(location.id, assume_role: location_role)
      expect(Aws::AssumeRoleCredentials).to receive(:new)
        .with(role_arn: location_role, role_session_name: Config.aws_role_session_name)
        .at_least(:once).and_return(static_credentials)
      stub_eks(ca_pem: real_ca)

      expect(cluster.client).to be_a(WalListener::ClusterClient)
    end

    it "falls back to static keys when neither role is set" do
      aws_credential
      expect(Aws::AssumeRoleCredentials).not_to receive(:new)
      stub_eks(ca_pem: real_ca)

      expect(cluster.client).to be_a(WalListener::ClusterClient)
    end
  end

  describe "endpoint and CA discovery" do
    it "reads both from the cloud API rather than from stored columns" do
      aws_credential
      stub_eks(endpoint: "https://abc.gr7.us-west-2.eks.amazonaws.com", ca_pem: real_ca)
      row = cluster
      row.client

      # Both come from DescribeCluster; neither is a column, and neither is exposed
      # as a reader any more -- #client is the only consumer.
      expect(described_class::DESCRIPTION_CACHE[row.id])
        .to eq({endpoint: "https://abc.gr7.us-west-2.eks.amazonaws.com", ca: real_ca})
      expect(described_class.columns).not_to include(:cluster_endpoint, :cluster_ca)
    end

    it "describes the cluster once and caches for the process lifetime" do
      aws_credential
      eks = stub_eks(ca_pem: real_ca)
      expect(eks).to receive(:describe_cluster).once.and_call_original

      row = cluster
      3.times { row.client }
      # A distinct model instance for the same cluster reuses the cached lookup.
      described_class[location.id].client
    end

    it "keys the cache by row, so same-region same-name clusters stay separate" do
      aws_credential
      stub_eks(endpoint: "https://first.eks.amazonaws.com", ca_pem: real_ca)
      first = cluster(cluster_name: "shared")
      first.client

      other_location = Location.create(name: "us-west-2", display_name: "other-display-name", ui_name: "other-ui-name", visible: true, provider: "aws")
      LocationCredentialAws.create_with_id(other_location.id, access_key: "AKIAEXAMPLEKEYID5678", secret_key: "wJalrXUtnFEMI-other-secret")
      second = described_class.create(cluster_name: "shared") { it.id = other_location.id }
      stub_eks(endpoint: "https://second.eks.amazonaws.com", ca_pem: real_ca)
      second.client

      expect(described_class::DESCRIPTION_CACHE.keys).to contain_exactly(first.id, second.id)
      expect(described_class::DESCRIPTION_CACHE[first.id][:endpoint]).to eq("https://first.eks.amazonaws.com")
      expect(described_class::DESCRIPTION_CACHE[second.id][:endpoint]).to eq("https://second.eks.amazonaws.com")
    end

    it "raises a clear error when there is neither a cluster role nor an AWS credential" do
      expect { cluster.client }
        .to raise_error(/has no AWS credential/)
    end
  end

  describe "#client" do
    it "builds a ClusterClient for this cluster, unmemoized so each carries a fresh token" do
      aws_credential
      ca = Util.create_root_certificate(common_name: "eks ca", duration: 60 * 60).first
      stub_eks(endpoint: "https://abc.gr7.us-west-2.eks.amazonaws.com", ca_pem: ca)
      row = cluster

      first = row.client
      expect(first).to be_a(WalListener::ClusterClient)
      # The token presign expires in 60s, so handing back a cached client would
      # eventually hand back a dead one.
      expect(row.client).not_to be(first)
    end
  end

  # The cache lives on PostgresWalListenerCluster::Aws rather than LocationCredentialAws so
  # the fork adds nothing to that upstream file.
  describe "credential caching" do
    it "assumes a role once and reuses it across mints" do
      expect(Aws::AssumeRoleCredentials).to receive(:new)
        .with(role_arn: cell_role, role_session_name: Config.aws_role_session_name)
        .once.and_return(static_credentials)

      row = cluster(cluster_role_arn: cell_role)
      3.times { row.cluster_client_token }
    end

    it "keys the cache by ARN, so a rotated role assumes again" do
      allow(Aws::AssumeRoleCredentials).to receive(:new).and_return(static_credentials)
      rotated = "arn:aws:iam::1:role/rotated"

      row = cluster(cluster_role_arn: cell_role)
      row.cluster_client_token
      row.aws.update(cluster_role_arn: rotated)
      row.reload
      row.cluster_client_token

      expect(PostgresWalListenerCluster::Aws::CREDENTIALS_CACHE.keys).to contain_exactly(cell_role, rotated)
    end
  end

  # ProviderDispatcher requires every provider to implement the same set, so these
  # exist and raise rather than being omitted. Asserting on them keeps that honest:
  # implementing GKE replaces a raise, it does not add a method.
  describe "non-AWS providers" do
    def cluster_in(provider, name)
      loc = Location.create(name:, provider:, display_name: name, ui_name: name, visible: true)
      described_class.create(cluster_name: "some-cluster") { it.id = loc.id }
    end

    it "raises for GCP, where GKE is not supported yet" do
      row = cluster_in("gcp", "wlc-gcp-region")
      # #client resolves the endpoint first, so it surfaces the discovery raise.
      expect { row.client }.to raise_error(/GKE is not supported yet/)
      expect { row.cluster_client_token }.to raise_error(/GKE is not supported yet/)
    end

    it "raises for metal, which has no managed Kubernetes to host listeners" do
      row = cluster_in("hetzner", "wlc-metal-region")
      expect { row.client }.to raise_error(/metal locations have no wal-listener cluster/)
      expect { row.cluster_client_token }.to raise_error(/metal locations have no wal-listener cluster/)
    end
  end

  describe "#cluster_client_token" do
    it "mints a short-lived STS-presigned token bound to the cluster" do
      aws_credential

      token = cluster(cluster_name: "walg-operator-poc").cluster_client_token
      url = decode(token)

      expect(token).to start_with("k8s-aws-v1.")
      expect(url).to include("sts.us-west-2.amazonaws.com")
      expect(url).to include("Action=GetCallerIdentity")
      # Bound to this one cluster, and short-lived.
      expect(url).to include("x-k8s-aws-id")
      expect(url).to include("X-Amz-Expires=60")
      # The signing key is never transmitted, only the signature and key id.
      expect(token).not_to include("wJalrXUtnFEMI")
      expect(url).to include("AKIAEXAMPLEKEYID1234")
    end

    it "does not call the cloud API to mint" do
      aws_credential
      expect(Aws::EKS::Client).not_to receive(:new)
      expect(cluster.cluster_client_token).to start_with("k8s-aws-v1.")
    end

    it "raises a clear error when there is neither a cluster role nor an AWS credential" do
      expect { cluster.cluster_client_token }
        .to raise_error(/has no AWS credential/)
    end
  end
end
