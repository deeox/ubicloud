# frozen_string_literal: true

require_relative "../../model"
require "aws-sdk-iam"

class PostgresWalShadow < Sequel::Model
  many_to_one :project
  many_to_one :postgres_resource
  many_to_one :vm, read_only: true
  one_to_one :strand, key: :id, read_only: true

  plugin ResourceMethods, encrypted_columns: %i[base_ch_config api_ch_config]
  plugin ProviderDispatcher, __FILE__
  plugin SemaphoreMethods, :update_config, :resume, :restart, :upgrade, :refresh_certificates, :configure_otel, :destroy

  DEFAULT_STORAGE_SIZE_GIB = 40
  # consecutive failed status polls (every 30s in wait) before the walshadow
  # counts as down: pages, and stops reporting itself as running
  STATUS_FAILURE_THRESHOLD = 5
  STATUS_ERROR_MAX_BYTES = 2000
  STATUS_ERROR_MAX_AGE = 10 * 60
  MIN_VCPUS = 2

  def self.default_vm_size(postgres_resource)
    source = vm_size_option(postgres_resource.target_vm_size)
    family = source.family
    local = "#{family}d"
    if Option::VmSizes.any? { it.family == local && it.arch == source.arch } &&
        BillingRate.from_resource_properties("VmVCpu", local, postgres_resource.location.name)
      family = local
    end
    family_sizes = Option::VmSizes.select { it.family == family && it.arch == source.arch && it.vcpus >= MIN_VCPUS }
    vcpus = [source.vcpus / 4, family_sizes.map(&:vcpus).min].max
    family_sizes.select { it.vcpus <= vcpus }.max_by(&:vcpus).name
  end

  def self.vm_size_option(vm_size)
    Option::VmSizes.find { it.name == vm_size }
  end

  # base_ch_config contract shared by assemble and the update_config escape hatch
  def self.validate_ch_config!(ch_config)
    parsed = begin
      ChConfig.parse(ch_config)
    rescue ChConfig::ParseError
      fail Validation::ValidationFailed.new({ch_config: "must be valid TOML"})
    end
    fail Validation::ValidationFailed.new({ch_config: "must contain a [ch] config section"}) unless parsed.key?("ch")
  end

  def location
    postgres_resource.location
  end

  def timeline
    postgres_resource.representative_server&.timeline
  end

  # The timeline's own policy on the role the VM already has, so walshadow
  # reads the bucket off the instance profile. VM destroy detaches it.
  def attach_s3_policy_if_needed
    return unless Config.aws_postgres_iam_access
    return unless (tl = timeline)&.aws?
    return unless (role_name = vm.aws_instance&.iam_role)

    tl.location.location_credential_aws.iam_client.attach_role_policy(role_name:, policy_arn: tl.aws_s3_policy_arn)
  end

  # The daemon's [backup] table. Inert until a bootstrap mode reads it.
  def backup_config_hash
    tl = timeline
    return {} unless tl&.aws?

    {"backup" => {
      "archive" => "s3://#{tl.ubid}",
      "region" => tl.location.name,
      "endpoint" => tl.blob_storage_endpoint,
      "force_path_style" => true,
    }}
  end

  def backup_config_toml
    ChConfig.render_toml(backup_config_hash)
  end

  # Planned switchover steps from walshadow docs/failover.md. ctl persists into
  # 90-ctl.toml, which sorts after the API's 50-api.toml and survives its rewrites
  def switchover_pause
    vm.sshable.cmd("sudo -u postgres walshadow-stream ctl pause")
  end

  def switchover_repoint(server)
    vm.sshable.cmd("sudo -u postgres walshadow-stream ctl apply", stdin: source_config_toml(server))
  end

  def source_config_toml(server)
    ChConfig.render_toml({"source" => {"host" => server.vm.private_ipv4_string}})
  end

  # unset rather than resume, so a pause set through the API still holds
  def switchover_resume
    vm.sshable.cmd("sudo -u postgres walshadow-stream ctl unset", stdin: ChConfig.render_toml({"stream" => {"paused" => ""}}))
  end

  def ctl_status
    ChConfig.parse_status_toml(vm.sshable.cmd("sudo -u postgres walshadow-stream ctl status"))
  end

  def promotion_ready?
    status = ctl_status
    status["promotion_ready"] == true && status["target_in_recovery"] == true
  end

  def display_location
    postgres_resource.display_location
  end

  def path
    "#{postgres_resource.path}/wal-shadow"
  end

  def status_error
    status&.[]("error")
  end

  def status_error_count
    status&.[]("error_count").to_i
  end

  def status_error_stale?
    at = status&.[]("error_at")
    !at.nil? && Time.parse(at) < Time.now - STATUS_ERROR_MAX_AGE
  end

  def status_failing?
    status_error_count >= STATUS_FAILURE_THRESHOLD
  end

  LIVE_LABELS = %w[wait configure_otel upgrade upgrade_rhizome wait_upgrade_rhizome install_release restart_daemon wait_daemon_healthy revert_release].freeze

  def display_state
    return "deleting" if destroy_set? || destroying_set? || strand.nil?
    return "creating" unless LIVE_LABELS.include?(strand.label)
    status_failing? ? "unavailable" : "running"
  end

  def needs_upgrade?
    !target_walshadow_version.nil? && target_walshadow_version != walshadow_version
  end

  def status_fresh?
    !status.nil? && status_error_count.zero?
  end

  def upgradable?
    return false unless status_fresh?
    status["source_timeline"].to_i > 0 && status["crossing_blocked_on"].to_s.empty?
  end

  def release_base(version)
    "#{Config.walshadow_release_base_url.chomp("/")}/#{version}"
  end

  def release_checksums(version, pg_version, arch)
    release = PgWalshadowRelease.find(walshadow_version: version, pg_version:, arch:, family: image_family)
    raise "No walshadow release found for #{version} (PostgreSQL #{pg_version}, #{arch}, #{image_family})" unless release
    release
  end

  # nil on a VM whose binary still comes from its image, which writes a
  # build-info without a release version
  def installed_walshadow_version
    vm.sshable.cmd("cat /usr/local/share/walshadow/build-info")[/^WALSHADOW_VERSION=(\S+)$/, 1]
  end

  # the unit restarts itself only after it has failed, so this separates a
  # daemon that is still coming up from one that cannot run at all
  def daemon_restarting?
    status&.dig("daemon_restarts").to_i > 0
  end

  def api_config_hash
    api_ch_config ? JSON.parse(api_ch_config) : {}
  end

  def api_config_toml
    ChConfig.render_toml(api_config_hash)
  end

  def base_config_hash
    ChConfig.parse(base_ch_config)
  end

  # what the daemon ends up with: ch-config.d/50-api.toml is deep-merged over
  # ch-config.toml in filename order
  def effective_config_hash
    ChConfig.deep_merge(base_config_hash, api_config_hash)
  end

  def ch_config_hash
    ch = effective_config_hash["ch"]
    ch.is_a?(Hash) ? ch : {}
  end

  def clickhouse_info
    ch = ch_config_hash
    {
      host: ch["host"],
      port: ch["port"],
      database: ch["database"],
      user: ch["user"],
      secure: ch["secure"],
    }
  end

  def merge_api_config!(config)
    update(api_ch_config: JSON.generate(ChConfig.deep_merge(api_config_hash, config)))
  end

  def unset_api_config!(keys)
    update(api_ch_config: JSON.generate(ChConfig.delete_paths(api_config_hash, keys)))
  end

  def otel_otlp_destination
    postgres_resource.otel_otlp_destination
  end

  def otel_token_audience
    otel_otlp_destination&.auth_audience
  end

  def otel_token_metadata
    # the gateway cross-checks postgres_server_id against ubi.postgres_server_ubid,
    # so walshadow borrows the representative server's ubid. The role claim is only
    # required to be present, so it carries the same value the metrics are labelled with.
    {
      postgres_server_id: postgres_resource.representative_server.ubid,
      postgres_server_role: "walshadow",
      postgres_wal_shadow_id: ubid,
      postgres_resource_id: postgres_resource.ubid,
      postgres_resource_uuid: postgres_resource.id,
    }
  end
end

# Table: postgres_wal_shadow
# Columns:
#  id                       | uuid                     | PRIMARY KEY DEFAULT gen_random_ubid_uuid(921)
#  created_at               | timestamp with time zone | NOT NULL DEFAULT CURRENT_TIMESTAMP
#  project_id               | uuid                     | NOT NULL
#  postgres_resource_id     | uuid                     | NOT NULL
#  vm_id                    | uuid                     |
#  data_on_boot_volume      | boolean                  | NOT NULL DEFAULT true
#  base_ch_config           | text                     | NOT NULL
#  api_ch_config            | text                     |
#  status                   | jsonb                    |
#  status_at                | timestamp with time zone |
#  walshadow_version        | text                     |
#  target_walshadow_version | text                     |
#  image_family             | text                     | NOT NULL DEFAULT 'ubuntu-2204'::text
# Indexes:
#  postgres_wal_shadow_pkey                     | PRIMARY KEY btree (id)
#  postgres_wal_shadow_postgres_resource_id_key | UNIQUE btree (postgres_resource_id)
# Check constraints:
#  image_family_check | (image_family = ANY (ARRAY['ubuntu-2204'::text, 'ubuntu-2604'::text]))
# Foreign key constraints:
#  postgres_wal_shadow_postgres_resource_id_fkey | (postgres_resource_id) REFERENCES postgres_resource(id)
#  postgres_wal_shadow_project_id_fkey           | (project_id) REFERENCES project(id)
#  postgres_wal_shadow_vm_id_fkey                | (vm_id) REFERENCES vm(id) ON DELETE SET NULL
