# frozen_string_literal: true

# Validate clickgresApi.config.setup from a helm values file against the
# UbicloudSetup schema at the repo root (setup_config.schema.json).
#
# Usage: bundle exec ruby validate_setup_config.rb <values.yaml> <schema.json>
#
# Exits 0 if the setup block is valid, 1 with a list of errors otherwise.

require "json"
require "json_schema"
require "yaml"

values_path, schema_path = ARGV
abort "usage: validate_setup_config.rb <values.yaml> <schema.json>" unless values_path && schema_path

values = YAML.safe_load_file(values_path, permitted_classes: [], aliases: false)
setup = values.dig("clickgresApi", "config", "setup")
abort "no clickgresApi.config.setup found in #{values_path}" unless setup

schema = JsonSchema.parse!(JSON.parse(File.read(schema_path)))
schema.expand_references!

valid, errors = schema.validate(setup)

if valid
  puts "OK: clickgresApi.config.setup in #{values_path} matches #{schema_path}"
  exit 0
end

warn "FAIL: clickgresApi.config.setup in #{values_path} does not match #{schema_path}"
errors.each do |e|
  location = e.path.empty? ? "(root)" : e.path.join("/")
  warn "  - #{location}: #{e.message} [#{e.type}]"
end
exit 1
