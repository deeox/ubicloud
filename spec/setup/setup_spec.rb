# frozen_string_literal: true

require "tempfile"
require_relative "../../setup"

RSpec.describe "UbicloudSetup" do
  describe "should be always true" do
    it "hides locations that don't match clickgres pattern" do
      # Create test locations
      Location.create(
        name: "test-location",
        ui_name: "Test Location",
        display_name: "Test Location",
        provider: "aws",
        visible: true,
        project_id: nil,
      )

      Location.create(
        name: "clickgres-location",
        display_name: "Clickgres Location",
        ui_name: "Clickgres Location-clickgres",
        provider: "aws",
        visible: true,
        project_id: nil,
      )

      expect(Location.where(name: "test-location").first.visible).to be true
      # Run the method
      UbicloudSetup.hide_default_locations

      # Check that non-clickgres location is hidden
      expect(Location.where(name: "test-location").first.visible).to be false

      # Check that clickgres location is still visible
      expect(Location.where(name: "clickgres-location").first.visible).to be true
    end
  end

  describe "setup ubicloud" do
    it "create everything" do
      expect(Account.count).to eq 0
      expect(Project.count).to eq 0
      expect(ApiKey.count).to eq 0
      project_id = UBID.generate UBID::TYPE_PROJECT
      expect(project_id.to_s[0..1]).to eq "pj"
      UbicloudSetup.setup_ubicloud("email@domain.com", "password", "project-name", project_id.to_uuid)
      expect(Account.count).to eq 1
      expect(Project.count).to eq 1
      expect(ApiKey.count).to eq 1
    end

    it "use existing account" do
      Account.create(email: "email@domain.com", status_id: 2)
      expect(Account.count).to eq 1
      expect(Project.count).to eq 0
      expect(ApiKey.count).to eq 0
      project_id = UBID.generate UBID::TYPE_PROJECT
      expect(project_id.to_s[0..1]).to eq "pj"
      UbicloudSetup.setup_ubicloud("email@domain.com", "password", "project-name", project_id.to_uuid)
      expect(Account.count).to eq 1
      expect(Project.count).to eq 1
      expect(ApiKey.count).to eq 1
    end

    it "use existing project" do
      account = Account.create(email: "email@domain.com", status_id: 2)
      project = account.create_project_with_default_policy("project-name")
      expect(Account.count).to eq 1
      expect(Project.count).to eq 1
      UbicloudSetup.setup_ubicloud("email@domain.com", "password", "project-name", UBID.from_uuidish(project.id).to_uuid)
      expect(Account.count).to eq 1
      expect(Project.count).to eq 1
    end

    it "use existing api key" do
      account = Account.create(email: "email@domain.com", status_id: 2)
      project = account.create_project_with_default_policy("project-name")
      ApiKey.create_personal_access_token(account, project:)
      expect(Account.count).to eq 1
      expect(Project.count).to eq 1
      expect(ApiKey.count).to eq 1
      UbicloudSetup.setup_ubicloud("email@domain.com", "password", "project-name", UBID.from_uuidish(project.id).to_uuid)
      expect(Account.count).to eq 1
      expect(Project.count).to eq 1
      expect(ApiKey.count).to eq 1
    end
  end

  describe "setup_bot_account" do
    let(:account) { Account.create(email: "admin@domain.com", status_id: 2) }
    let(:project) { account.create_project_with_default_policy("project-name") }

    it "creates bot account and PAT with read-only access" do
      project
      expect(Account.count).to eq 1
      expect(ApiKey.count).to eq 0
      result = UbicloudSetup.setup_bot_account("bot@domain.com", "bot-password", project.id)
      expect(Account.count).to eq 2
      expect(ApiKey.count).to eq 1
      expect(result[:project_id]).to eq project.id
      expect(result[:token]).to eq "[REDACTED]"
      bot_account = Account.where(email: "bot@domain.com").first
      expect(bot_account).not_to be_nil

      # Bot account should be added to the project
      expect(bot_account.projects_dataset.where(id: project.id).count).to eq 1

      # Bot account's default project should be set
      bot_account.reload
      expect(bot_account.default_project).to eq project

      api_key = ApiKey.where(owner_id: bot_account.id, project_id: project.id).first
      expect(api_key).not_to be_nil
      expect(api_key.unrestricted_token_for_project?(project.id)).to be false

      # ACEs should be created for the API key (PAT)
      api_key_aces = AccessControlEntry.where(project_id: project.id, subject_id: api_key.id).all
      api_key_ace_actions = api_key_aces.map { |ace| ActionType[ace.action_id]&.name }
      expect(api_key_ace_actions).to contain_exactly("Postgres:view", "Project:view")

      # ACEs should also be created for the bot account itself
      account_aces = AccessControlEntry.where(project_id: project.id, subject_id: bot_account.id).all
      account_ace_actions = account_aces.map { |ace| ActionType[ace.action_id]&.name }
      expect(account_ace_actions).to contain_exactly("Postgres:view", "Project:view")
    end

    it "adds bot account to project and sets default project" do
      project
      UbicloudSetup.setup_bot_account("bot@domain.com", "bot-password", project.id)
      bot_account = Account.where(email: "bot@domain.com").first
      expect(bot_account.projects_dataset.where(id: project.id).count).to eq 1
      bot_account.reload
      expect(bot_account.default_project).to eq project
    end

    it "does not add bot account to project if already a member" do
      project
      bot_account = Account.create(email: "bot@domain.com", status_id: 2)
      bot_account.add_project project
      member_count_before = bot_account.projects_dataset.where(id: project.id).count
      expect(member_count_before).to eq 1
      UbicloudSetup.setup_bot_account("bot@domain.com", "bot-password", project.id)
      # Account should still only be associated once (no duplicate)
      expect(bot_account.projects_dataset.where(id: project.id).count).to eq 1
    end

    it "reuses existing bot account" do
      project
      Account.create(email: "bot@domain.com", status_id: 2)
      expect(Account.count).to eq 2
      UbicloudSetup.setup_bot_account("bot@domain.com", "bot-password", project.id)
      expect(Account.count).to eq 2
      expect(ApiKey.count).to eq 1
    end

    it "reuses existing bot PAT and is idempotent" do
      project
      bot_account = Account.create(email: "bot@domain.com", status_id: 2)
      ApiKey.create_personal_access_token(bot_account, project:)
      expect(ApiKey.count).to eq 1
      UbicloudSetup.setup_bot_account("bot@domain.com", "bot-password", project.id)
      expect(ApiKey.count).to eq 1
      api_key = ApiKey.where(owner_id: bot_account.id, project_id: project.id).first
      # 2 ACEs for API key, 2 ACEs for bot account (one per READ_ONLY_ACTIONS each)
      expect(AccessControlEntry.where(project_id: project.id, subject_id: api_key.id).count).to eq 2
      expect(AccessControlEntry.where(project_id: project.id, subject_id: bot_account.id).count).to eq 2
      # Running again should not create duplicate ACEs
      UbicloudSetup.setup_bot_account("bot@domain.com", "bot-password", project.id)
      expect(AccessControlEntry.where(project_id: project.id, subject_id: api_key.id).count).to eq 2
      expect(AccessControlEntry.where(project_id: project.id, subject_id: bot_account.id).count).to eq 2
    end

    it "fails if project does not exist" do
      expect {
        UbicloudSetup.setup_bot_account("bot@domain.com", "bot-password", SecureRandom.uuid)
      }.to raise_error(/not found for bot account/)
    end
  end

  describe "setup_oidc_provider" do
    let(:target_uuid) { SecureRandom.uuid }
    let(:oidc_config) {
      UbicloudSetup::OidcProviderConfig.new(
        display_name: "Test OIDC Provider",
        url: "https://accounts.google.com",
        client_id: "test-client-id",
        client_secret: "test-client-secret",
      )
    }

    before do
      stub_oidc_discovery("https://accounts.google.com")
      stub_oidc_discovery("https://updated.example.com")
    end

    it "creates OIDC provider with deterministic target UUID" do
      expect(OidcProvider.count).to eq 0
      UbicloudSetup.setup_oidc_provider(target_uuid, oidc_config)
      expect(OidcProvider.count).to eq 1
      provider = OidcProvider[target_uuid]
      expect(provider).not_to be_nil
      expect(provider.display_name).to eq "Test OIDC Provider"
    end

    it "persists group_prefix and allowed_domains from config" do
      config = UbicloudSetup::OidcProviderConfig.new(
        display_name: "Test OIDC Provider",
        url: "https://accounts.google.com",
        client_id: "test-client-id",
        client_secret: "test-client-secret",
        group_prefix: "AG-ubicloud-",
        allowed_domains: ["example.com", "other.com"],
      )
      UbicloudSetup.setup_oidc_provider(target_uuid, config)
      provider = OidcProvider[target_uuid]
      expect(provider.group_prefix).to eq "AG-ubicloud-"
      expect(provider.allowed_domains).to eq ["example.com", "other.com"]
    end

    it "strips whitespace from group_prefix but preserves an intentional empty string" do
      config = UbicloudSetup::OidcProviderConfig.new(
        display_name: "Test OIDC Provider",
        url: "https://accounts.google.com",
        client_id: "test-client-id",
        client_secret: "test-client-secret",
        group_prefix: "  ",
      )
      UbicloudSetup.setup_oidc_provider(target_uuid, config)
      expect(OidcProvider[target_uuid].group_prefix).to eq ""
    end

    it "coerces a non-string group_prefix instead of raising" do
      config = UbicloudSetup::OidcProviderConfig.new(
        display_name: "Test OIDC Provider",
        url: "https://accounts.google.com",
        client_id: "test-client-id",
        client_secret: "test-client-secret",
        group_prefix: 123,
      )
      UbicloudSetup.setup_oidc_provider(target_uuid, config)
      expect(OidcProvider[target_uuid].group_prefix).to eq "123"
    end

    it "normalizes allowed_domains: strips whitespace, drops blanks/nils, and dedupes case-insensitively" do
      config = UbicloudSetup::OidcProviderConfig.new(
        display_name: "Test OIDC Provider",
        url: "https://accounts.google.com",
        client_id: "test-client-id",
        client_secret: "test-client-secret",
        allowed_domains: [" Example.com ", "example.com", "", nil, "other.com"],
      )
      UbicloudSetup.setup_oidc_provider(target_uuid, config)
      expect(OidcProvider[target_uuid].allowed_domains).to eq ["example.com", "other.com"]
    end

    it "replaces existing provider with same UUID (idempotent)" do
      UbicloudSetup.setup_oidc_provider(target_uuid, oidc_config)
      expect(OidcProvider.count).to eq 1
      updated_config = UbicloudSetup::OidcProviderConfig.new(
        display_name: "Updated OIDC Provider",
        url: "https://updated.example.com",
        client_id: "updated-client-id",
        client_secret: "updated-client-secret",
      )
      UbicloudSetup.setup_oidc_provider(target_uuid, updated_config)
      expect(OidcProvider.count).to eq 1
      expect(OidcProvider[target_uuid].display_name).to eq "Updated OIDC Provider"
    end
  end

  describe "with project" do
    let(:project_id) { UBID.generate UBID::TYPE_PROJECT }
    let(:project) do
      p = Project.new(name: "project-name")
      p.id = project_id.to_uuid
      p.save_changes
    end

    before do
      PgAwsAmi.create(aws_location_name: "some-region", pg_version: "18", arch: "x64", aws_ami_id: "ami-12345678")
    end

    it "has existing pg amis" do
      expect(PgAwsAmi.count).to be > 0
      expect(PgAwsAmi.where(aws_location_name: "some-region", pg_version: "18", arch: "x64").first).to have_attributes(aws_ami_id: "ami-12345678", family: "ubuntu-2204")
      UbicloudSetup.update_pg_amis("ubuntu-2204", "some-region", "pg18", {arch_x64: "ami-88888888", arch_arm64: "ami-99999999"})
      expect(PgAwsAmi.where(aws_location_name: "some-region", pg_version: "18", arch: "x64").first).to have_attributes(aws_ami_id: "ami-88888888")
    end

    it "registers pg amis per family without touching the other family's rows" do
      UbicloudSetup.update_pg_amis("ubuntu-2604", "some-region", "pg18", {arch_x64: "ami-26040000", arch_arm64: "ami-26040001"})
      expect(PgAwsAmi.where(aws_location_name: "some-region", pg_version: "18", arch: "x64").order(:family).select_map([:family, :aws_ami_id])).to eq [["ubuntu-2204", "ami-12345678"], ["ubuntu-2604", "ami-26040000"]]
      expect(PgAwsAmi.where(aws_location_name: "some-region", pg_version: "18", arch: "arm64", family: "ubuntu-2604").select_map(:aws_ami_id)).to eq ["ami-26040001"]
    end

    it "upserts a pg_gce_image row, updating pg_versions in place on re-run" do
      PgGceImage.dataset.destroy
      name = "postgres-ubuntu-2404-x64-20260218"
      UbicloudSetup.update_pg_gce_images([UbicloudSetup::PgGceImageConfig.new(gce_image_name: name, arch: "x64", family: "ubuntu-2204", pg_versions: ["16", "17"])])
      img = PgGceImage.where(arch: "x64", gce_image_name: name)
      expect(img.count).to eq 1
      expect(img.first).to have_attributes(pg_versions: ["16", "17"], family: "ubuntu-2204")

      # same (arch, gce_image_name) key -> update in place, no duplicate row
      UbicloudSetup.update_pg_gce_images([UbicloudSetup::PgGceImageConfig.new(gce_image_name: name, arch: "x64", family: "ubuntu-2204", pg_versions: ["16", "17", "18"])])
      expect(img.count).to eq 1
      expect(img.first.pg_versions).to eq(["16", "17", "18"])
    end

    it "deletes stale pg_gce_image rows for (arch, family) pairs present in the config, leaving other pairs alone" do
      PgGceImage.dataset.destroy
      PgGceImage.create(gce_image_name: "postgres-ubuntu-2204-x64-old", arch: "x64", family: "ubuntu-2204", pg_versions: ["16", "17"])
      PgGceImage.create(gce_image_name: "postgres-ubuntu-2204-arm64-old", arch: "arm64", family: "ubuntu-2204", pg_versions: ["16", "17"])
      PgGceImage.create(gce_image_name: "postgres-ubuntu-2604-x64-old", arch: "x64", family: "ubuntu-2604", pg_versions: ["16", "17"])

      UbicloudSetup.update_pg_gce_images([UbicloudSetup::PgGceImageConfig.new(gce_image_name: "postgres-ubuntu-2204-x64-new", arch: "x64", family: "ubuntu-2204", pg_versions: ["16", "17", "18"])])

      expect(PgGceImage.where(arch: "x64").order(:family).select_map([:family, :gce_image_name])).to eq [["ubuntu-2204", "postgres-ubuntu-2204-x64-new"], ["ubuntu-2604", "postgres-ubuntu-2604-x64-old"]]
      expect(PgGceImage.where(arch: "arm64").select_map(:gce_image_name)).to eq ["postgres-ubuntu-2204-arm64-old"]
    end

    it "does nothing when no pg_gce_images are configured" do
      PgGceImage.dataset.destroy
      PgGceImage.create(gce_image_name: "postgres-ubuntu-2204-x64-old", arch: "x64", pg_versions: ["16"])
      UbicloudSetup.update_pg_gce_images([])
      expect(PgGceImage.count).to eq 1
    end

    it "add_location" do
      old_count = Location.count

      UbicloudSetup.add_location(UbicloudSetup::LocationConfig.new(account_name: "account_name", name: "test-location", region: "region", role: "role", dns_suffix: "dns_suffix"))
      expect(Location.count).to eq(old_count + 1)
      expect(LocationCredentialAws.count).to eq 1
      # match the location 1:1
      location = Location.where(display_name: "test-location").first
      expect(location).to have_attributes(
        name: "region",
        ui_name: "account_name",
        display_name: "test-location",
        provider: "aws",
        visible: true,
        project_id: nil,
      )
      expect(LocationCredentialAws.last).to have_attributes(
        id: location.id,
        access_key: nil,
        secret_key: nil,
        assume_role: "role",
      )
    end

    it "update existing location and add new location credentials for existing location" do
      Location.create(
        name: "region",
        ui_name: "account_name",
        display_name: "test-location",
        provider: "aws",
        visible: true,
        project_id: nil,
      )
      old_count = Location.count
      expect(LocationCredentialAws.count).to eq 0
      UbicloudSetup.add_location(UbicloudSetup::LocationConfig.new(account_name: "account_name", name: "test-location", region: "region", role: "role", dns_suffix: "dns_suffix"))
      expect(Location.count).to eq(old_count)
      expect(LocationCredentialAws.count).to eq 1
      # match the location 1:1
      location = Location.where(display_name: "test-location").first
      expect(location).to have_attributes(
        name: "region",
        ui_name: "account_name",
        display_name: "test-location",
        provider: "aws",
        visible: true,
        project_id: nil,
        dns_suffix: "dns_suffix",
      )
      expect(LocationCredentialAws.last).to have_attributes(
        id: location.id,
        access_key: nil,
        secret_key: nil,
        assume_role: "role",
      )
    end

    it "update existing existing location and credentials" do
      location = Location.create(
        name: "region",
        ui_name: "account_name",
        display_name: "test-location",
        provider: "aws",
        visible: true,
        project_id: nil,
      )
      LocationCredentialAws.create_with_id(
        location.id,
        access_key: nil,
        secret_key: nil,
        assume_role: "role",
      )
      old_count = Location.count
      expect(LocationCredentialAws.count).to eq 1
      UbicloudSetup.add_location(UbicloudSetup::LocationConfig.new(account_name: "account_name", name: "test-location", region: "region", role: "role2", dns_suffix: "dns_suffix"))
      expect(Location.count).to eq(old_count)
      expect(LocationCredentialAws.count).to eq 1
      # match the location 1:1
      location = Location.where(display_name: "test-location").first
      expect(location).to have_attributes(
        name: "region",
        ui_name: "account_name",
        display_name: "test-location",
        provider: "aws",
        visible: true,
        project_id: nil,
        dns_suffix: "dns_suffix",
      )
      expect(LocationCredentialAws.last).to have_attributes(
        id: location.id,
        access_key: nil,
        secret_key: nil,
        assume_role: "role2",
      )
    end

    it "updates an existing otel_otlp_destination in place" do
      location = Location.create(name: "region", ui_name: "account_name", display_name: "test-location", provider: "aws", visible: true, project_id: nil)
      OtelOtlpDestination.create(
        otlp_data_endpoint: "https://old.example.com:4317",
        otlp_arrow_endpoint: "https://old-arrow.example.com:4317",
        logs_endpoint: "https://old-logs.example.com:4317",
        metrics_endpoint: "https://old-metrics.example.com:4317",
        auth_audience: "https://old.example.com",
      ) { it.id = location.id }

      updated = UbicloudSetup::OtelOtlpDestinationConfig.new(
        otlp_data_endpoint: "https://new.example.com:4317",
        otlp_arrow_endpoint: "https://new-arrow.example.com:4317",
        logs_endpoint: "https://new-logs.example.com:4317",
        metrics_endpoint: "https://new-metrics.example.com:4317",
        auth_audience: "https://new.example.com",
      )
      UbicloudSetup.add_location(UbicloudSetup::LocationConfig.new(account_name: "account_name", name: "test-location", region: "region", role: "role", dns_suffix: "dns_suffix", otel_otlp_destination: updated))

      expect(OtelOtlpDestination.count).to eq 1
      expect(OtelOtlpDestination[location.id]).to have_attributes(
        otlp_data_endpoint: "https://new.example.com:4317",
        otlp_arrow_endpoint: "https://new-arrow.example.com:4317",
        logs_endpoint: "https://new-logs.example.com:4317",
        metrics_endpoint: "https://new-metrics.example.com:4317",
        auth_audience: "https://new.example.com",
      )
    end

    it "creates a wal_listener_cluster when the location has none" do
      location = Location.create(name: "region", ui_name: "account_name", display_name: "test-location", provider: "aws", visible: true, project_id: nil)
      cfg = UbicloudSetup::WalListenerClusterConfig.new(cluster_name: "c", egress_cidr: "0.0.0.0/0", zones: "usw2-az1", s3_principal_arn: "arn")
      UbicloudSetup.add_location(UbicloudSetup::LocationConfig.new(account_name: "account_name", name: "test-location", region: "region", role: "role", dns_suffix: "dns_suffix", wal_listener_cluster: cfg))
      expect(PostgresWalListenerCluster[location.id]).to have_attributes(cluster_name: "c", zones: "usw2-az1")
      expect(PostgresWalListenerClusterAws[location.id]).to have_attributes(s3_principal_arn: "arn")
    end

    it "updates an existing wal_listener_cluster in place" do
      location = Location.create(name: "region", ui_name: "account_name", display_name: "test-location", provider: "aws", visible: true, project_id: nil)
      PostgresWalListenerCluster.create(cluster_name: "old") { it.id = location.id }
      updated = UbicloudSetup::WalListenerClusterConfig.new(cluster_name: "new", egress_cidr: "10.0.0.0/8", zones: "usw2-az2", s3_principal_arn: "arn2")
      UbicloudSetup.add_location(UbicloudSetup::LocationConfig.new(account_name: "account_name", name: "test-location", region: "region", role: "role", dns_suffix: "dns_suffix", wal_listener_cluster: updated))
      expect(PostgresWalListenerCluster.count).to eq 1
      expect(PostgresWalListenerCluster[location.id]).to have_attributes(cluster_name: "new", zones: "usw2-az2")
      expect(PostgresWalListenerClusterAws[location.id]).to have_attributes(s3_principal_arn: "arn2")
    end

    # The parent row existing does not imply the AWS side row does: a cell seeded before
    # the side table was split out has the former and not the latter, so re-running setup
    # has to cope with either.
    it "updates an existing AWS side row in place rather than creating a second one" do
      location = Location.create(name: "region", ui_name: "account_name", display_name: "test-location", provider: "aws", visible: true, project_id: nil)
      PostgresWalListenerCluster.create(cluster_name: "old") { it.id = location.id }
      PostgresWalListenerClusterAws.create(cluster_role_arn: "old-role", s3_principal_arn: "old-arn") { it.id = location.id }
      cfg = UbicloudSetup::WalListenerClusterConfig.new(cluster_name: "new", cluster_role_arn: "new-role", egress_cidr: "10.0.0.0/8", zones: "usw2-az2", s3_principal_arn: "new-arn")
      UbicloudSetup.add_location(UbicloudSetup::LocationConfig.new(account_name: "account_name", name: "test-location", region: "region", role: "role", dns_suffix: "dns_suffix", wal_listener_cluster: cfg))
      expect(PostgresWalListenerClusterAws.count).to eq 1
      expect(PostgresWalListenerClusterAws[location.id]).to have_attributes(cluster_role_arn: "new-role", s3_principal_arn: "new-arn")
    end

    it "creates a GCP side row, and no AWS one, for a GCP location" do
      location = Location.create(name: "region", ui_name: "account_name", display_name: "test-location", provider: "gcp", visible: true, project_id: nil)
      cfg = UbicloudSetup::WalListenerClusterConfig.new(cluster_name: "c", cluster_role_arn: "arn", egress_cidr: "0.0.0.0/0", zones: "us-east1-b", s3_principal_arn: "arn", gcs_principal: "serviceAccount:wl@p.iam.gserviceaccount.com")
      UbicloudSetup.add_location(UbicloudSetup::LocationConfig.new(account_name: "account_name", name: "test-location", region: "region", role: "role", dns_suffix: "dns_suffix", wal_listener_cluster: cfg))
      expect(PostgresWalListenerCluster[location.id]).to have_attributes(cluster_name: "c")
      expect(PostgresWalListenerClusterAws[location.id]).to be_nil
      expect(PostgresWalListenerClusterGcp[location.id]).to have_attributes(gcs_principal: "serviceAccount:wl@p.iam.gserviceaccount.com")
    end

    it "updates an existing GCP side row in place rather than creating a second one" do
      location = Location.create(name: "region", ui_name: "account_name", display_name: "test-location", provider: "gcp", visible: true, project_id: nil)
      PostgresWalListenerCluster.create(cluster_name: "old") { it.id = location.id }
      PostgresWalListenerClusterGcp.create(gcs_principal: "serviceAccount:old@p.iam.gserviceaccount.com") { it.id = location.id }
      cfg = UbicloudSetup::WalListenerClusterConfig.new(cluster_name: "new", cluster_project_id: "cell-project", gcs_principal: "serviceAccount:new@p.iam.gserviceaccount.com")
      UbicloudSetup.add_location(UbicloudSetup::LocationConfig.new(account_name: "account_name", name: "test-location", region: "region", role: "role", dns_suffix: "dns_suffix", wal_listener_cluster: cfg))
      expect(PostgresWalListenerClusterGcp.count).to eq 1
      expect(PostgresWalListenerClusterGcp[location.id]).to have_attributes(cluster_project_id: "cell-project", gcs_principal: "serviceAccount:new@p.iam.gserviceaccount.com")
    end

    it "creates no provider side row for a metal location" do
      location = Location.create(name: "region", ui_name: "account_name", display_name: "test-location", provider: "hetzner", visible: true, project_id: nil)
      cfg = UbicloudSetup::WalListenerClusterConfig.new(cluster_name: "c", s3_principal_arn: "arn", gcs_principal: "serviceAccount:wl@p.iam.gserviceaccount.com")
      UbicloudSetup.add_location(UbicloudSetup::LocationConfig.new(account_name: "account_name", name: "test-location", region: "region", role: "role", dns_suffix: "dns_suffix", wal_listener_cluster: cfg))
      expect(PostgresWalListenerCluster[location.id]).to have_attributes(cluster_name: "c")
      expect(PostgresWalListenerClusterAws[location.id]).to be_nil
      expect(PostgresWalListenerClusterGcp[location.id]).to be_nil
    end

    it "normalizes an empty dns_suffix to nil" do
      UbicloudSetup.add_location(UbicloudSetup::LocationConfig.new(account_name: "account_name", name: "test-location", region: "region", role: "role", dns_suffix: ""))
      expect(Location.where(display_name: "test-location").first.dns_suffix).to be_nil
    end

    it "add_location for gcp provider creates a gcp location and gcp credential" do
      UbicloudSetup.add_location(UbicloudSetup::LocationConfig.new(
        account_name: "gcp-account", name: "GCP US Central 1", region: "gcp-us-central1",
        provider: "gcp", gcp_project_id: "my-gcp-project",
        service_account_email: "clickgres@my-gcp-project.iam.gserviceaccount.com",
      ))
      location = Location.where(display_name: "GCP US Central 1").first
      expect(location).to have_attributes(
        name: "gcp-us-central1",
        ui_name: "gcp-account",
        provider: "gcp",
        visible: true,
        project_id: nil,
      )
      expect(LocationCredentialAws.count).to eq 0
      expect(LocationCredentialGcp.count).to eq 1
      expect(LocationCredentialGcp[location.id]).to have_attributes(
        project_id: "my-gcp-project",
        service_account_email: "clickgres@my-gcp-project.iam.gserviceaccount.com",
        credentials_json: nil,
      )
    end

    it "add_location for gcp provider adds a credential to an existing gcp location" do
      Location.create(name: "gcp-us-central1", ui_name: "gcp-account", display_name: "GCP US Central 1", provider: "gcp", visible: true, project_id: nil)
      expect(LocationCredentialGcp.count).to eq 0
      UbicloudSetup.add_location(UbicloudSetup::LocationConfig.new(
        account_name: "gcp-account", name: "GCP US Central 1", region: "gcp-us-central1",
        provider: "gcp", gcp_project_id: "my-gcp-project",
        service_account_email: "clickgres@my-gcp-project.iam.gserviceaccount.com",
      ))
      location = Location.where(display_name: "GCP US Central 1").first
      expect(LocationCredentialGcp.count).to eq 1
      expect(LocationCredentialGcp[location.id]).to have_attributes(
        project_id: "my-gcp-project",
        service_account_email: "clickgres@my-gcp-project.iam.gserviceaccount.com",
      )
    end

    it "add_location for gcp provider updates an existing gcp credential" do
      location = Location.create(name: "gcp-us-central1", ui_name: "gcp-account", display_name: "GCP US Central 1", provider: "gcp", visible: true, project_id: nil)
      LocationCredentialGcp.create_with_id(location.id, project_id: "old-project", service_account_email: "old@old-project.iam.gserviceaccount.com", credentials_json: nil)
      UbicloudSetup.add_location(UbicloudSetup::LocationConfig.new(
        account_name: "gcp-account", name: "GCP US Central 1", region: "gcp-us-central1",
        provider: "gcp", gcp_project_id: "new-project",
        service_account_email: "new@new-project.iam.gserviceaccount.com",
      ))
      expect(LocationCredentialGcp.count).to eq 1
      expect(LocationCredentialGcp[location.id]).to have_attributes(
        project_id: "new-project",
        service_account_email: "new@new-project.iam.gserviceaccount.com",
      )
    end
  end

  describe ".visible_gcp_location_names" do
    it "returns gcp locations marked project_visible (defaulting to true), excluding hidden and non-gcp" do
      locations = [
        UbicloudSetup::LocationConfig.new(region: "gcp-us-central1", provider: "gcp", project_visible: true),
        UbicloudSetup::LocationConfig.new(region: "gcp-us-east4", provider: "gcp", project_visible: false),
        UbicloudSetup::LocationConfig.new(region: "gcp-us-west1", provider: "gcp"),
        UbicloudSetup::LocationConfig.new(region: "us-west-2", provider: "aws", project_visible: true),
      ]
      expect(UbicloudSetup.visible_gcp_location_names(locations)).to eq ["gcp-us-central1", "gcp-us-west1"]
    end
  end

  describe ".ensure_location_nexus_strand" do
    let(:project) { Project.create(name: "test") }
    let(:aws_location) do
      loc = Location.create(name: "us-west-2", ui_name: "test-aws", display_name: "AWS", provider: "aws", project_id: project.id, visible: true)
      LocationCredentialAws.create_with_id(loc.id, access_key: "k", secret_key: "s")
      loc
    end
    let(:gcp_location) do
      loc = Location.create(name: "gcp-us-east1", ui_name: "test-gcp", display_name: "GCP", provider: "gcp", project_id: project.id, visible: true)
      LocationCredentialGcp.create_with_id(loc.id, project_id: "p", service_account_email: "a@b.c", credentials_json: nil)
      loc
    end
    let(:hetzner_location) do
      Location.create(name: "hetzner-fsn1", ui_name: "test-hetzner", display_name: "Hetzner", provider: "hetzner", project_id: project.id, visible: true)
    end

    it "creates a LocationNexus strand for a new AWS location" do
      aws_location
      expect {
        UbicloudSetup.ensure_location_nexus_strand(aws_location.name, aws_location.ui_name)
      }.to change { Strand.where(prog: "LocationNexus", id: aws_location.id).count }.from(0).to(1)
    end

    it "creates a LocationNexus strand for a new GCP location" do
      gcp_location
      expect {
        UbicloudSetup.ensure_location_nexus_strand(gcp_location.name, gcp_location.ui_name)
      }.to change { Strand.where(prog: "LocationNexus", id: gcp_location.id).count }.from(0).to(1)
    end

    it "is idempotent when the strand already exists" do
      aws_location
      Strand.create_with_id(aws_location, prog: "LocationNexus", label: "wait")
      expect {
        UbicloudSetup.ensure_location_nexus_strand(aws_location.name, aws_location.ui_name)
      }.not_to change { Strand.where(prog: "LocationNexus", id: aws_location.id).count }
    end

    it "no-ops when the location is not found" do
      expect {
        UbicloudSetup.ensure_location_nexus_strand("missing", "nowhere")
      }.not_to change { Strand.count }
    end

    it "no-ops for non-AWS non-GCP providers" do
      hetzner_location
      expect {
        UbicloudSetup.ensure_location_nexus_strand(hetzner_location.name, hetzner_location.ui_name)
      }.not_to change { Strand.where(prog: "LocationNexus").count }
    end

    it "swallows the unique-constraint violation when another replica wins the race" do
      aws_location
      expect(Strand).to receive(:create_with_id).and_raise(Sequel::UniqueConstraintViolation.new("dup"))
      expect(Clog).to receive(:emit).with(/Creating LocationNexus strand/).ordered
      expect(Clog).to receive(:emit).with(/was created concurrently/).ordered
      expect {
        UbicloudSetup.ensure_location_nexus_strand(aws_location.name, aws_location.ui_name)
      }.not_to raise_error
    end
  end

  describe ".ensure_billing_invariants_strand" do
    def strand_count = Strand.where(prog: "Postgres::CheckBillingInvariants").count
    let(:project_id) { Project.generate_uuid }

    it "creates the singleton strand when absent, with project_id in its frame" do
      expect { UbicloudSetup.ensure_billing_invariants_strand(project_id) }.to change { strand_count }.from(0).to(1)
      strand = Strand[Prog::Postgres::CheckBillingInvariants::STRAND_ID]
      expect(strand.label).to eq "wait"
      expect(strand.stack.first["project_id"]).to eq project_id
    end

    it "is idempotent when the strand already exists" do
      UbicloudSetup.ensure_billing_invariants_strand(project_id)
      expect { UbicloudSetup.ensure_billing_invariants_strand(project_id) }.not_to change { strand_count }
    end

    it "swallows the unique-constraint violation when another replica wins the race" do
      id = Prog::Postgres::CheckBillingInvariants::STRAND_ID
      # Row inserted between the guard's Strand[id] miss and the real
      # create_with_id call below, so that call raises for real.
      expect(Clog).to receive(:emit).with(/Creating Postgres::CheckBillingInvariants strand/).ordered.and_wrap_original do |original, *args|
        original.call(*args)
        Strand.create_with_id(id, prog: "Postgres::CheckBillingInvariants", label: "wait", stack: [{"project_id" => project_id}])
      end
      expect(Clog).to receive(:emit).with(/was created concurrently/).ordered.and_call_original
      UbicloudSetup.ensure_billing_invariants_strand(project_id)
      expect(strand_count).to eq 1
    end
  end

  describe ".ensure_backup_metering_strand" do
    def metering_strand_count = Strand.where(prog: "Postgres::MeterBackupStorage").count

    it "creates the singleton strand when absent" do
      expect { UbicloudSetup.ensure_backup_metering_strand }.to change { metering_strand_count }.from(0).to(1)
      expect(Strand[Prog::Postgres::MeterBackupStorage::STRAND_ID].label).to eq "wait"
    end

    it "is idempotent when the strand already exists" do
      UbicloudSetup.ensure_backup_metering_strand
      expect { UbicloudSetup.ensure_backup_metering_strand }.not_to change { metering_strand_count }
    end

    it "swallows the unique-constraint violation when another replica wins the race" do
      id = Prog::Postgres::MeterBackupStorage::STRAND_ID
      expect(Clog).to receive(:emit).with(/Creating Postgres::MeterBackupStorage strand/).ordered.and_wrap_original do |original, *args|
        original.call(*args)
        Strand.create_with_id(id, prog: "Postgres::MeterBackupStorage", label: "wait")
      end
      expect(Clog).to receive(:emit).with(/was created concurrently/).ordered.and_call_original
      UbicloudSetup.ensure_backup_metering_strand
      expect(metering_strand_count).to eq 1
    end
  end

  describe "with project and location" do
    let(:project_id) { UBID.generate UBID::TYPE_PROJECT }
    let(:postgres_service_hostname) { "pg.clickhouse-tests.com" }
    let(:project) do
      p = Project.new(name: "project-name")
      p.id = project_id.to_uuid
      p.save_changes
    end
    let(:location) { Location.create(name: "region", ui_name: "account_name", display_name: "test-location", provider: "aws", visible: true, project_id: nil, dns_suffix: "dns_suffix2") }
    let(:location_credential) { LocationCredentialAws.create_with_id(location.id, access_key: nil, secret_key: nil, assume_role: "role") }

    before do
      allow(Config).to receive(:dns_service_project_id).and_return(project.id).at_least(:once)
      allow(Validation).to receive(:validate_billing_rate).at_least(:once)
      allow(Prog::DnsZone::SetupDnsServerVm).to receive(:assemble)
    end

    it "fail on missing dns suffix" do
      expect(DnsServer.count).to eq 0
      expect(DnsZone.count).to eq 0
      expect {
        UbicloudSetup.setup_dns_for_location(project_id, UbicloudSetup::LocationConfig.new(account_name: "account_name", name: "test-location", region: "region", role: "role", dns_suffix: ""), vm_size: "m7i.large", boot_image: "ami-test123")
      }.to raise_error(RuntimeError, /no dns_suffix/)
      expect(DnsServer.count).to eq 0
      expect(DnsZone.count).to eq 0
    end

    it "add dns entries for location" do
      # Location.create(name: "region", ui_name: "account_name", display_name: "test-location", provider: "aws", visible: true, project_id: nil, dns_suffix: "dns_suffix2")
      expect(Config).to receive("postgres_service_hostname").at_least(:once).and_return(postgres_service_hostname)
      expect(DnsServer.count).to eq 0
      expect(DnsZone.count).to eq 0
      UbicloudSetup.setup_dns_for_location(project.id, UbicloudSetup::LocationConfig.new(account_name: location.ui_name, name: location.display_name, region: location.name, role: location_credential.assume_role, dns_suffix: location.dns_suffix), vm_size: "m7i.large", boot_image: "ami-test123")
      expect(DnsServer.count).to eq 1
      expect(DnsZone.count).to eq 1
      # Match Location, DNS Server and DnsZone 1:1
      location = Location.where(display_name: "test-location").first
      expect(DnsServer.where(name: "dns_suffix2").count).to eq 0
      # expect(DnsServer.first).to eq []
      expect(location.dns_suffix).to eq "dns_suffix2"
      dns_server = DnsServer.where(name: "dns_suffix2.pg.clickhouse-tests.com").first
      dns_zone = DnsZone.where(name: "dns_suffix2.pg.clickhouse-tests.com", project_id: project.id).first
      expect(dns_server).to have_attributes(
                            name: "dns_suffix2.pg.clickhouse-tests.com",
                          )
      expect(dns_zone).to have_attributes(
        name: "dns_suffix2.pg.clickhouse-tests.com",
        project_id: project.id,
      )
      expect(dns_server.dns_zones).to eq [dns_zone]
    end

    it "add dns zone for existing DNS server" do
      expect(Config).to receive("postgres_service_hostname").at_least(:once).and_return(postgres_service_hostname)
      dns_server = DnsServer.create(name: "dns_suffix2.pg.clickhouse-tests.com")
      expect(DnsZone.count).to eq 0
      expect(DnsServer.count).to eq 1
      UbicloudSetup.setup_dns_for_location(project.id, UbicloudSetup::LocationConfig.new(account_name: location.ui_name, name: location.display_name, region: location.name, role: location_credential.assume_role, dns_suffix: location.dns_suffix), vm_size: "m7i.large", boot_image: "ami-test123")
      expect(DnsZone.count).to eq 1
      expect(DnsServer.count).to eq 1
      dns_zone = DnsZone.where(name: "dns_suffix2.pg.clickhouse-tests.com", project_id: project.id).first
      expect(dns_zone).to have_attributes(
        name: "dns_suffix2.pg.clickhouse-tests.com",
        project_id: project.id,
      )
      expect(dns_server.dns_zones).to eq [dns_zone]
    end

    it "add existing DNS zones to existing DNS servers" do
      expect(Config).to receive("postgres_service_hostname").at_least(:once).and_return(postgres_service_hostname)
      dns_server = DnsServer.create(name: "dns_suffix2.pg.clickhouse-tests.com")
      dns_zone = DnsZone.create(name: "dns_suffix2.pg.clickhouse-tests.com", project_id: project.id)
      expect(DnsZone.count).to eq 1
      expect(DnsServer.count).to eq 1
      expect(dns_server.dns_zones.length).to eq 0
      UbicloudSetup.setup_dns_for_location(project.id, UbicloudSetup::LocationConfig.new(account_name: location.ui_name, name: location.display_name, region: location.name, role: location_credential.assume_role, dns_suffix: location.dns_suffix), vm_size: "m7i.large", boot_image: "ami-test123")
      expect(DnsZone.count).to eq 1
      expect(DnsServer.count).to eq 1
      expect(DnsServer.first).to eq dns_server
      expect(DnsZone.first).to eq dns_zone
      dns_server.reload
      expect(dns_server.dns_zones.length).to eq 1
    end

    it "create strand for existing dns zone and server" do
      expect(Config).to receive("postgres_service_hostname").at_least(:once).and_return(postgres_service_hostname)
      dns_server = DnsServer.create(name: "dns_suffix2.pg.clickhouse-tests.com")
      dns_zone = DnsZone.create(name: "dns_suffix2.pg.clickhouse-tests.com", project_id: project.id)
      dns_zone.add_dns_server dns_server
      expect(DnsZone.count).to eq 1
      expect(DnsServer.count).to eq 1
      expect(dns_server.dns_zones.length).to eq 1
      UbicloudSetup.setup_dns_for_location(project.id, UbicloudSetup::LocationConfig.new(account_name: location.ui_name, name: location.display_name, region: location.name, role: location_credential.assume_role, dns_suffix: location.dns_suffix), vm_size: "m7i.large", boot_image: "ami-test123")
      expect(DnsZone.count).to eq 1
      expect(DnsServer.count).to eq 1
      expect(dns_server.dns_zones).to eq [dns_zone]
      expect(dns_server.dns_zones.length).to eq 1
    end

    it "do not create strand for dns zone, server, strand existing" do
      expect(Config).to receive("postgres_service_hostname").at_least(:once).and_return(postgres_service_hostname)
      dns_server = DnsServer.create(name: "dns_suffix2.pg.clickhouse-tests.com")
      dns_zone = DnsZone.create(name: "dns_suffix2.pg.clickhouse-tests.com", project_id: project.id)
      dns_zone.add_dns_server dns_server
      strand = Strand.create_with_id(dns_zone.id, prog: "DnsZone::DnsZoneNexus", label: "wait")
      expect(DnsZone.count).to eq 1
      expect(DnsServer.count).to eq 1
      expect(dns_server.dns_zones).to eq [dns_zone]
      expect(dns_server.dns_zones.length).to eq 1
      UbicloudSetup.setup_dns_for_location(project.id, UbicloudSetup::LocationConfig.new(account_name: location.ui_name, name: location.display_name, region: location.name, role: location_credential.assume_role, dns_suffix: location.dns_suffix), vm_size: "m7i.large", boot_image: "ami-test123")
      expect(DnsZone.count).to eq 1
      expect(DnsServer.count).to eq 1
      expect(dns_server.dns_zones).to eq [dns_zone]
      expect(dns_server.dns_zones.length).to eq 1
      expect(Strand[dns_zone.id]).to eq strand
    end

    it "provisions VMs when count is below target" do
      expect(Config).to receive("postgres_service_hostname").at_least(:once).and_return(postgres_service_hostname)
      dns_server = DnsServer.create(name: "dns_suffix2.pg.clickhouse-tests.com")
      dns_zone = DnsZone.create(name: "dns_suffix2.pg.clickhouse-tests.com", project_id: project.id)
      dns_zone.add_dns_server dns_server

      expect(Prog::DnsZone::SetupDnsServerVm).to receive(:assemble).twice
        .with(dns_server, vm_size: "m7i.large", location_id: location.id, boot_image: "ami-test123", restrict_ssh_to_control_plane: true)
      UbicloudSetup.setup_dns_for_location(project.id, UbicloudSetup::LocationConfig.new(account_name: location.ui_name, name: location.display_name, region: location.name, role: location_credential.assume_role, dns_suffix: location.dns_suffix), vm_size: "m7i.large", boot_image: "ami-test123")
    end

    it "provisions gcp VMs with the caller-provided size and image" do
      gcp_location = Location.create(name: "gcp-us-central1", ui_name: "gcp-account", display_name: "GCP US Central 1", provider: "gcp", visible: true, project_id: nil, dns_suffix: "gcp-central")
      expect(Config).to receive("postgres_service_hostname").at_least(:once).and_return(postgres_service_hostname)

      expect(Prog::DnsZone::SetupDnsServerVm).to receive(:assemble).twice
        .with(an_instance_of(DnsServer), vm_size: "c4a-standard-lssd-4", location_id: gcp_location.id, boot_image: "ubuntu-noble", restrict_ssh_to_control_plane: true)
      UbicloudSetup.setup_dns_for_location(project.id, UbicloudSetup::LocationConfig.new(account_name: "gcp-account", name: "GCP US Central 1", region: "gcp-us-central1", provider: "gcp", dns_suffix: "gcp-central"), vm_size: "c4a-standard-lssd-4", boot_image: "ubuntu-noble")

      expect(DnsServer.where(name: "gcp-central.pg.clickhouse-tests.com").count).to eq 1
      expect(DnsZone.where(name: "gcp-central.pg.clickhouse-tests.com", project_id: project.id).count).to eq 1
    end

    it "does not provision VMs when target is already met" do
      expect(Config).to receive("postgres_service_hostname").at_least(:once).and_return(postgres_service_hostname)
      dns_server = DnsServer.create(name: "dns_suffix2.pg.clickhouse-tests.com")
      dns_zone = DnsZone.create(name: "dns_suffix2.pg.clickhouse-tests.com", project_id: project.id)
      dns_zone.add_dns_server dns_server

      # Create 2 VMs already associated with the DNS server
      2.times do |i|
        vm = Vm.create(
          family: "standard",
          cores: 1,
          name: "test-vm-#{i}",
          location:,
          arch: "x64",
          unix_user: "ubi",
          public_key: "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQDPKr8KLN8F test@example.com",
          boot_image: "ubuntu-jammy",
          vcpus: 2,
          memory_gib: 4,
          project_id: project.id,
        )
        dns_server.add_vm(vm)
      end

      expect(Prog::DnsZone::SetupDnsServerVm).not_to receive(:assemble)
      UbicloudSetup.setup_dns_for_location(project.id, UbicloudSetup::LocationConfig.new(account_name: location.ui_name, name: location.display_name, region: location.name, role: location_credential.assume_role, dns_suffix: location.dns_suffix), vm_size: "m7i.large", boot_image: "ami-test123")
    end

    it "counts running strands towards target" do
      expect(Config).to receive("postgres_service_hostname").at_least(:once).and_return(postgres_service_hostname)
      dns_server = DnsServer.create(name: "dns_suffix2.pg.clickhouse-tests.com")
      dns_zone = DnsZone.create(name: "dns_suffix2.pg.clickhouse-tests.com", project_id: project.id)
      dns_zone.add_dns_server dns_server

      # Create 1 existing VM
      vm = Vm.create(
        family: "standard",
        cores: 1,
        name: "test-vm",
        location:,
        arch: "x64",
        unix_user: "ubi",
        public_key: "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQDPKr8KLN8F test@example.com",
        boot_image: "ubuntu-jammy",
        vcpus: 2,
        memory_gib: 4,
        project_id: project.id,
      )
      dns_server.add_vm(vm)

      # Create 1 running strand
      Strand.create(prog: "DnsZone::SetupDnsServerVm", label: "start", stack: [{dns_server_id: dns_server.id}])

      # Should not provision any more VMs (1 existing + 1 running = 2 target)
      expect(Prog::DnsZone::SetupDnsServerVm).not_to receive(:assemble)
      UbicloudSetup.setup_dns_for_location(project.id, UbicloudSetup::LocationConfig.new(account_name: location.ui_name, name: location.display_name, region: location.name, role: location_credential.assume_role, dns_suffix: location.dns_suffix), vm_size: "m7i.large", boot_image: "ami-test123")
    end
  end

  def configs_dir
    File.join(__dir__, "configs")
  end

  def stub_setup_yaml_path(value)
    allow(ENV).to receive(:[]).and_call_original
    expect(ENV).to receive(:[]).at_least(:once).with("UBICLOUD_SETUP_YAML_PATH").and_return(value)
  end

  def stub_setup_yaml(filename)
    stub_setup_yaml_path(File.join(configs_dir, filename))
  end

  def stub_oidc_discovery(url)
    issuer = url.chomp("/")
    body = {
      issuer:,
      authorization_endpoint: "#{issuer}/o/oauth2/v2/auth",
      token_endpoint: "#{issuer}/token",
      userinfo_endpoint: "#{issuer}/v1/userinfo",
      jwks_uri: "#{issuer}/oauth2/v3/certs",
    }.to_json
    stub_request(:get, "#{issuer}/.well-known/openid-configuration")
      .to_return(status: 200, body:, headers: {"Content-Type" => "application/json"})
  end

  describe "setup_capacity_reservation" do
    let(:cr_loc) do
      Location.create(name: "us-west-2", ui_name: "cr-acct", display_name: "cr", provider: "aws", visible: true, project_id: nil)
    end

    def cr_config(enabled:, additional_capacity: 0.2)
      UbicloudSetup::LocationConfig.new(
        account_name: "cr-acct", name: "cr", region: "us-west-2", role: "role", dns_suffix: "c0",
        capacity_reservation: UbicloudSetup::CapacityReservationConfig.new(
          enabled:, enable_all_families: true, additional_capacity:,
        ),
      )
    end

    it "pauses an existing strand when the location is disabled, leaving it live and its ODCRs in place" do
      strand = Prog::CapacityReservation.assemble(location_id: cr_loc.id, instance_families: {}, additional_capacity: 0.2, enable_all_families: true)
      UbicloudSetup.setup_capacity_reservation(cr_config(enabled: false))
      expect(Semaphore.where(strand_id: strand.id, name: "pause").count).to eq(1)
      expect(Strand[strand.id]).not_to be_nil
      expect(Strand[strand.id].exitval).to be_nil
    end

    it "does not add a second pause when the disabled strand is already paused (idempotent across deploys)" do
      strand = Prog::CapacityReservation.assemble(location_id: cr_loc.id, instance_families: {}, additional_capacity: 0.2, enable_all_families: true)
      Semaphore.incr(strand.id, "pause")
      UbicloudSetup.setup_capacity_reservation(cr_config(enabled: false))
      expect(Semaphore.where(strand_id: strand.id, name: "pause").count).to eq(1)
    end

    it "resumes (clears pause) a previously-disabled location on re-enable and updates its inputs" do
      LocationCredentialAws.create_with_id(cr_loc.id, access_key: nil, secret_key: nil, assume_role: "role")
      strand = Prog::CapacityReservation.assemble(location_id: cr_loc.id, instance_families: {}, additional_capacity: 0.2, enable_all_families: true)
      Semaphore.incr(strand.id, "pause")
      expect(Semaphore.where(strand_id: strand.id, name: "pause").count).to eq(1)

      UbicloudSetup.setup_capacity_reservation(cr_config(enabled: true, additional_capacity: 0.45))

      expect(Semaphore.where(strand_id: strand.id, name: "pause").count).to eq(0)
      expect(strand.reload.stack.first["additional_capacity"]).to eq(0.45)
    end

    it "is a no-op for gcp locations (ODCRs are AWS-only)" do
      # enabled: true would create a live strand for a non-gcp location (see the
      # resume test above and the e2e us-west-2 assertion); the provider guard
      # short-circuits before that, so no strand is created.
      gcp_loc = Location.create(name: "gcp-us-central1", ui_name: "gcp-account", display_name: "GCP US Central 1", provider: "gcp", visible: true, project_id: nil)
      UbicloudSetup.setup_capacity_reservation(UbicloudSetup::LocationConfig.new(
        account_name: "gcp-account", name: "GCP US Central 1", region: "gcp-us-central1", provider: "gcp",
        capacity_reservation: UbicloudSetup::CapacityReservationConfig.new(enabled: true, enable_all_families: true, additional_capacity: 0.2),
      ))
      expect(Prog::CapacityReservation.live_strand(gcp_loc.id)).to be_nil
    end
  end

  describe "run_ch_ubi e2e" do
    let(:project_id) { UBID.generate UBID::TYPE_PROJECT }
    let(:project) do
      p = Project.new(name: "project-name")
      p.id = project_id.to_uuid
      p.save_changes
    end

    before do
      allow(Config).to receive(:dns_service_project_id).and_return(project.id).at_least(:once)
      allow(Validation).to receive(:validate_billing_rate).at_least(:once)
      allow(Prog::DnsZone::SetupDnsServerVm).to receive(:assemble)
      stub_oidc_discovery("https://accounts.google.com")
    end

    it "runs ubicloud setup" do
      stub_setup_yaml("setup_test.yaml")
      UbicloudSetup.run_ch_ubi
      expect(Account.count).to eq 2
      expect(Account.where(email: "observability-bot-test@clickhouse.com").count).to eq 1
      expect(ApiKey.count).to eq 2

      # GCP family ffs are enabled unconditionally (like the AWS ones), even for aws-only configs.
      project = Project.where(name: "clickgres-development").first
      %w[c4_standard_lssd c4_highmem_lssd c4d_standard_lssd c4d_highmem_lssd z3_highmem_standardlssd z3_highmem_highlssd
        n2_standard_2xlssd n2_standard_4xlssd n2_highmem_2xlssd n2_highmem_4xlssd n2_highmem_8xlssd n2_highmem_16xlssd].each do |family|
        expect(project.send(:"get_ff_enable_#{family}")).to be(true), "expected ff enable_#{family} to be enabled"
      end

      expect(project.get_ff_postgres_branching).to be(true)

      us_west_2 = Location.where(name: "us-west-2", ui_name: "dev-us-west-2-cell0-clickgres").first
      us_east_1 = Location.where(name: "us-east-1", ui_name: "dev-us-east-1-cell0-clickgres").first
      expect(OtelOtlpDestination[us_west_2.id]).to have_attributes(
        otlp_data_endpoint: "https://otel-data.example.com:4317",
        otlp_arrow_endpoint: "https://otel-arrow.example.com:4317",
        logs_endpoint: "https://otel-logs.example.com:4317",
        metrics_endpoint: "https://otel-metrics.example.com:4317",
        auth_audience: "https://otel.example.com",
      )
      expect(OtelOtlpDestination[us_east_1.id]).to be_nil

      # us-west-2 has capacity_reservation.enabled, us-east-1 does not.
      cr_strand = Prog::CapacityReservation.live_strand(us_west_2.id)
      expect(cr_strand).not_to be_nil
      expect(cr_strand.stack.first).to include("enable_all_families" => true, "additional_capacity" => 0.2, "allowed_capacity_decrease" => 0.3,
        "reconcile_interval" => 600, "remove_orphaned_reservations" => true, "min_available_az_insufficient_action" => "WARN")
      expect(Prog::CapacityReservation.live_strand(us_east_1.id)).to be_nil
    end

    it "fails on missing DNS Suffix" do
      stub_setup_yaml("setup_test_no_dns_suffix.yaml")
      expect { UbicloudSetup.run_ch_ubi }.to raise_error(RuntimeError, /no dns_suffix/)
    end

    it "fails for gcp locations without a dns_suffix" do
      stub_setup_yaml("setup_test_gcp.yaml")
      expect { UbicloudSetup.run_ch_ubi }.to raise_error(RuntimeError, /has no dns_suffix/)
    end

    it "creates gcp locations and gates UI visibility via project_visible" do
      stub_setup_yaml("setup_test_gcp_dns.yaml")
      UbicloudSetup.run_ch_ubi
      central = Location.where(name: "gcp-us-central1", ui_name: "dev-gcp-us-central1-clickgres").first
      east = Location.where(name: "gcp-us-east4", ui_name: "dev-gcp-us-east4-clickgres").first
      expect(central).not_to be_nil
      expect(central.provider).to eq "gcp"
      expect(central.dns_suffix).to eq "gcp-central"
      expect(LocationCredentialGcp[central.id]).to have_attributes(
        project_id: "my-gcp-project",
        service_account_email: "clickgres-cell@my-gcp-project.iam.gserviceaccount.com",
        credentials_json: nil,
      )
      expect(east).not_to be_nil
      expect(LocationCredentialGcp[east.id]).not_to be_nil
      # project_visible drives the per-project visible_postgres_locations ff (the gcp UI gate):
      # central is visible, east is not.
      project = Project.where(name: "clickgres-development").first
      expect(project.get_ff_visible_postgres_locations).to eq ["gcp-us-central1"]
      expect(project.gcp_dedicated_subnet_vpcs).to be true

      expect(PgGceImage.where(arch: "x64", gce_image_name: "postgres-ubuntu-2404-x64-20260218").first&.pg_versions).to eq(["16", "17", "18"])
      expect(PgGceImage.where(arch: "arm64", gce_image_name: "postgres-ubuntu-2404-arm64-20260218").first&.pg_versions).to eq(["16", "17", "18"])
    end

    it "provisions dns for gcp locations that declare a dns_suffix" do
      stub_setup_yaml("setup_test_gcp_dns.yaml")
      UbicloudSetup.run_ch_ubi
      central = Location.where(name: "gcp-us-central1", ui_name: "dev-gcp-us-central1-clickgres").first
      east = Location.where(name: "gcp-us-east4", ui_name: "dev-gcp-us-east4-clickgres").first
      expect(central.dns_suffix).to eq "gcp-central"
      expect(east.dns_suffix).to eq "gcp-east"

      [["gcp-central", central], ["gcp-east", east]].each do |suffix, loc|
        dns_hostname = "#{suffix}.#{Config.postgres_service_hostname}"
        expect(DnsServer.where(name: dns_hostname).count).to eq 1
        expect(DnsZone.where(name: dns_hostname).count).to eq 1
        expect(Prog::DnsZone::SetupDnsServerVm).to have_received(:assemble).twice
          .with(an_instance_of(DnsServer), vm_size: "c4a-standard-lssd-4", location_id: loc.id, boot_image: "ubuntu-noble", restrict_ssh_to_control_plane: true)
      end
    end

    it "no cleanup default locations" do
      stub_setup_yaml("setup_test_no_cleanup.yaml")
      expect(UbicloudSetup).not_to receive(:hide_default_locations)
      UbicloudSetup.run_ch_ubi
    end

    it "does not have pg amis ubicloud setup" do
      stub_setup_yaml("setup_test_no_ami.yaml")
      expect { UbicloudSetup.run_ch_ubi }.not_to raise_error
    end

    it "fails on missing dns_server_amis" do
      stub_setup_yaml("setup_test_no_dns_amis.yaml")
      expect { UbicloudSetup.run_ch_ubi }.to raise_error(/DNS AMI not configured/)
    end

    it "raises on missing path" do
      stub_setup_yaml_path("")
      expect { UbicloudSetup.run_ch_ubi }.to raise_error(RuntimeError, /UBICLOUD_SETUP_YAML_PATH environment variable is not set/)
    end

    it "rejects pg_amis that is not keyed by image family" do
      Tempfile.create(["setup_flat_pg_amis", ".yaml"]) do |f|
        f.write(YAML.dump({
          "enabled" => false,
          "locations" => [],
          "pg_amis" => {"us-west-2" => {"pg18" => {"arch_x64" => "ami-0c846fb4ec0813310", "arch_arm64" => "ami-0a0669ad01c39bfec"}}},
        }))
        f.flush
        stub_setup_yaml_path(f.path)
        expect { UbicloudSetup.run_ch_ubi }.to raise_error(RuntimeError, /pg_amis must be keyed by image family \(ubuntu-2204, ubuntu-2604\); unknown keys: us-west-2/)
      end
    end

    it "sets up OIDC providers from config" do
      stub_setup_yaml("setup_test_with_oidc.yaml")
      expect(OidcProvider.count).to eq 0
      UbicloudSetup.run_ch_ubi
      expect(OidcProvider.count).to eq 1
      provider = OidcProvider["a1b2c3d4-e5f6-7890-abcd-ef1234567890"]
      expect(provider).not_to be_nil
      expect(provider.display_name).to eq "Test OIDC Provider"
    end

    it "skips OIDC setup when no oidc_providers in config" do
      stub_setup_yaml("setup_test_no_ami.yaml")
      UbicloudSetup.run_ch_ubi
      expect(OidcProvider.count).to eq 0
    end

    it "setup disabled should be noop" do
      stub_setup_yaml("setup_test_disabled.yaml")
      expect(UbicloudSetup).not_to receive(:setup_ubicloud)
      UbicloudSetup.run_ch_ubi
    end
  end

  describe "setup_config.schema.json" do
    require "json_schema"

    schema_path = File.expand_path("../../setup_config.schema.json", __dir__)
    schema = JsonSchema.parse!(JSON.parse(File.read(schema_path)))
    schema.expand_references!

    # Configs that should fail schema validation: their locations omit
    # dns_suffix, which both provider branches of the oneOf require.
    # setup_test_no_dns_suffix.yaml and setup_test_gcp.yaml were authored to
    # exercise the runtime dns_suffix-missing failure paths (aws and gcp
    # respectively); setup_test_disabled.yaml drives the `enabled: false`
    # no-op path and happens to also omit dns_suffix on its locations (those
    # locations are never read at runtime).
    location_one_of_failed = {type: :one_of_failed, message: /No subschema in "oneOf" matched/}
    invalid_configs = {
      "setup_test_no_dns_suffix.yaml" => [
        location_one_of_failed.merge(path: ["#", "locations", 0]),
        location_one_of_failed.merge(path: ["#", "locations", 1]),
      ],
      "setup_test_disabled.yaml" => [
        location_one_of_failed.merge(path: ["#", "locations", 0]),
        location_one_of_failed.merge(path: ["#", "locations", 1]),
      ],
      "setup_test_gcp.yaml" => [
        location_one_of_failed.merge(path: ["#", "locations", 0]),
        location_one_of_failed.merge(path: ["#", "locations", 1]),
      ],
    }

    Dir[File.join(__dir__, "configs", "setup_test*.yaml")].sort.each do |path|
      name = File.basename(path)
      if (expected_errors = invalid_configs[name])
        it "#{name} is intentionally invalid against the schema" do
          valid, errors = schema.validate(YAML.safe_load_file(path, permitted_classes: [], aliases: false))
          expect(valid).to be false
          expect(errors.size).to eq(expected_errors.size)
          errors.zip(expected_errors).each do |actual, expected|
            expect(actual).to have_attributes(type: expected[:type], path: expected[:path], message: match(expected[:message]))
          end
        end
      else
        it "#{name} is valid against the schema" do
          valid, errors = schema.validate(YAML.safe_load_file(path, permitted_classes: [], aliases: false))
          expect(valid).to be(true), -> { errors.map { |e| "#{e.path}: #{e.message}" }.join("\n") }
        end
      end
    end
  end
end
