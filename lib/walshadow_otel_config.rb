# frozen_string_literal: true

require "yaml"

class WalshadowOtelConfig
  def self.base_config
    YAML.dump({
      "receivers" => {"nop" => nil},
      "exporters" => {"nop" => nil},
      "service" => {"pipelines" => {"traces" => {"receivers" => ["nop"], "exporters" => ["nop"]}}},
    })
  end

  def initialize(instance:, postgres_server_ubid:, postgres_resource_ubid:, postgres_resource_uuid:, location_name:, logs_endpoint:, metrics_endpoint:, auth:)
    @instance = instance
    @postgres_server_ubid = postgres_server_ubid
    @postgres_resource_ubid = postgres_resource_ubid
    @postgres_resource_uuid = postgres_resource_uuid
    @location_name = location_name
    @logs_endpoint = logs_endpoint
    @metrics_endpoint = metrics_endpoint
    @auth = auth
  end

  def to_config
    YAML.dump(config_hash)
  end

  private

  def config_hash
    {
      "extensions" => extensions_hash,
      "receivers" => receivers_hash,
      "exporters" => exporters_hash,
      "processors" => processors_hash,
      "service" => service_hash,
    }
  end

  def extensions_hash
    hash = {
      "health_check" => {"endpoint" => "0.0.0.0:13133"},
      "file_storage/state" => {
        "directory" => "/home/otelcol/storage",
        "create_directory" => true,
        "compaction" => {
          "directory" => "/tmp/otelcol",
          "on_start" => true,
          "on_rebound" => true,
          "rebound_needed_threshold_mib" => 1024,
          "rebound_trigger_threshold_mib" => 100,
        },
      },
    }
    hash["bearertokenauth/otlp-export"] = {"filename" => "otlp-export.token"} if @auth
    hash
  end

  def receivers_hash
    {
      "journald" => {
        "storage" => "file_storage/state",
        "units" => ["walshadow.service"],
        "operators" => [
          {"id" => "add_journald_id", "type" => "add", "field" => "resource.otel_logs_receiver", "value" => "journald"},
          {"id" => "move_all_to_attrs", "type" => "move", "from" => "body", "to" => "attributes.journald"},
          {"id" => "move_journald_message", "type" => "move", "from" => "attributes.journald.MESSAGE", "to" => "body"},
          {"id" => "flatten_journald_attributes", "type" => "flatten", "field" => "attributes.journald"},
        ],
      },
      "prometheus/node" => prometheus_receiver("node", "localhost:9100"),
      "prometheus/walshadow" => prometheus_receiver("walshadow", "localhost:9484"),
    }
  end

  def prometheus_receiver(job, target)
    {
      "config" => {
        "scrape_configs" => [
          {"job_name" => job, "scrape_interval" => "30s", "static_configs" => [{"targets" => [target]}]},
        ],
      },
    }
  end

  def exporters_hash
    {
      "otlp/export_logs" => otlp_exporter(@logs_endpoint, 5000),
      "otlp/export_metrics" => otlp_exporter(@metrics_endpoint, 1000),
    }
  end

  def otlp_exporter(endpoint, queue_size)
    cfg = {
      "endpoint" => endpoint,
      "compression" => "zstd",
      "timeout" => "30s",
      "sending_queue" => {"enabled" => true, "storage" => "file_storage/state", "queue_size" => queue_size},
    }
    cfg["auth"] = {"authenticator" => "bearertokenauth/otlp-export"} if @auth
    cfg
  end

  def processors_hash
    {
      "resourcedetection/ec2" => {"detectors" => ["ec2"]},
      "resource/datagres" => {"attributes" => [{"key" => "service.source", "value" => "datagres", "action" => "upsert"}]},
      "resource/ubiMetadata" => {"attributes" => [
        {"key" => "ubi.postgres_wal_shadow_ubid", "value" => @instance, "action" => "upsert"},
        {"key" => "ubi.postgres_server_ubid", "value" => @postgres_server_ubid, "action" => "upsert"},
        {"key" => "ubi.postgres_server_role", "value" => "walshadow", "action" => "upsert"},
        {"key" => "ubi.postgres_resource_ubid", "value" => @postgres_resource_ubid, "action" => "upsert"},
        {"key" => "ubi.postgres_resource_uuid", "value" => @postgres_resource_uuid, "action" => "upsert"},
        {"key" => "ubi.location_name", "value" => @location_name, "action" => "upsert"},
      ]},
    }
  end

  def service_hash
    extensions = ["health_check", "file_storage/state"]
    extensions << "bearertokenauth/otlp-export" if @auth
    {
      "extensions" => extensions,
      "pipelines" => {
        "logs/from_node_logs" => {
          "receivers" => ["journald"],
          "processors" => ["resource/datagres", "resourcedetection/ec2", "resource/ubiMetadata"],
          "exporters" => ["otlp/export_logs"],
        },
        "metrics" => {
          "receivers" => ["prometheus/node", "prometheus/walshadow"],
          "processors" => ["resource/datagres", "resourcedetection/ec2", "resource/ubiMetadata"],
          "exporters" => ["otlp/export_metrics"],
        },
      },
      "telemetry" => {
        "resource" => {
          "service.otelcol.location" => "postgres_wal_shadow",
          "service.instance.id" => @instance,
          "service.name" => "otel-vm-agent",
        },
        "logs" => {"encoding" => "console"},
        "metrics" => {"level" => "normal"},
      },
    }
  end
end
