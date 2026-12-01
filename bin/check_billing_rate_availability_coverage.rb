#!/usr/bin/env ruby
# frozen_string_literal: true

# :nocov:

# Usage: check_billing_rate_availability_coverage.rb <provider>
#
# Checks that every instance family of the provider present in instance
# availability has, for each region in the billing matrix, the public rates a
# Postgres resource is billed with: VmVCpu for each server's VM, and the vCPU
# and storage rates of the primary and of a standby. Only public rates that are
# already active count, as at runtime; BYOC rates are out of scope. Families
# listed under the matrix's excludedFamilies are exempt. Exits non-zero on a gap
# and, when COVERAGE_REPORT_PATH is set, writes a Markdown report (used to
# comment on the PR) listing the missing rates per region.

require "yaml"

provider = ARGV.fetch(0) { abort "usage: #{$PROGRAM_NAME} <provider>" }
label = provider.upcase
marker = "<!-- billing-rate-availability-coverage-#{provider} -->"
override_paths = %w[vm postgres].map { "config/billing_rates/overrides/#{it}_#{provider}.yml" }

root = File.expand_path("..", __dir__)
matrix = YAML.load_file(File.join(root, "config/billing_rates_generator.yml"), permitted_classes: [Time])
availability = YAML.load_file(File.join(root, "config/instance_availability.yml"))
rates = override_paths.flat_map { YAML.load_file(File.join(root, it), permitted_classes: [Time]) }

generator = matrix.fetch(provider).fetch("billingRatesGenerator")
matrix_regions = generator.fetch("regions")
excluded = generator.fetch("excludedFamilies", [])
locations = availability.fetch("providers").fetch(provider).fetch("locations")

# Each rate type maps a VM family to the rate families that satisfy it, as the
# runtime lookups do. "standard" is PostgresResource::STANDARD_FLAVOR; storage
# falls back to it (BillingRate.postgres_storage_rate).
vcpu = ->(family) { ["standard-#{family}"] }
storage = ->(family) { ["standard-#{family}", "standard"] }
required = {
  "VmVCpu" => ->(family) { [family] },
  "PostgresVCpu" => vcpu,
  "PostgresStandbyVCpu" => vcpu,
  "PostgresStorage" => storage,
  "PostgresStandbyStorage" => storage,
}

# The rows BillingRate.from_resource_properties can select for a public
# resource: BYOC rates share the region name but never price one.
now = Time.now
priced = rates.select { it["byoc"] == false && it["active_from"] < now }
  .to_set { it.values_at("resource_type", "resource_family", "location") }

# A matrix region with no instance availability is reported rather than failed.
unchecked = (matrix_regions - locations.keys).sort
unchecked_note = unchecked.empty? ? "" : "Matrix regions with no instance availability, not checked: #{unchecked.join(", ")}."
warn unchecked_note unless unchecked.empty?

missing = (matrix_regions - unchecked).sort.each_with_object({}) do |region, acc|
  gaps = (locations.fetch(region).fetch("families", {}).keys - excluded).sort.filter_map do |family|
    types = required.reject { |type, rate_families| rate_families.call(family).any? { priced.include?([type, it, region]) } }.keys
    "#{family} (#{types.join(", ")})" unless types.empty?
  end
  acc[region] = gaps unless gaps.empty?
end

if missing.empty?
  if (path = ENV["COVERAGE_REPORT_PATH"])
    File.write(path, <<~MARKDOWN)
      #{marker}
      ## ✅ #{label} billing rates cover all available instance types

      Every #{label} instance family in `config/instance_availability.yml` now has its #{required.keys.join(", ")} billing rates for each region in the matrix. Any previously-reported gaps are **resolved**.

      #{unchecked_note}
    MARKDOWN
  end
  puts "OK: every available #{label} instance family has its #{required.keys.join(", ")} rates in each matrix region."
  exit 0
end

warn "Missing #{label} billing records for available instance types:"
missing.each { |region, families| warn "  #{region}: #{families.join(", ")}" }

if (path = ENV["COVERAGE_REPORT_PATH"])
  rows = missing.map { |region, families| "| #{region} | #{families.join(", ")} |" }.join("\n")
  File.write(path, <<~MARKDOWN)
    #{marker}
    ## 🔴🔴 Missing #{label} billing rates for available instance types 🔴🔴

    > [!CAUTION]
    > The following instance types are available (per `config/instance_availability.yml`) in these regions but are **missing billing rates** in #{override_paths.map { "`#{it}`" }.join(" or ")}:

    | Region | Instance types (missing rate types) |
    | --- | --- |
    #{rows}

    #{unchecked_note}

    ### 🚨🔴 **ACTION REQUIRED** 🔴🚨 — **Check in with Kaushik Iska, Kunal Gupta, Andrey Chudnovskiy and Kevin Biju** to provide billing details for these types to the Billing team.
  MARKDOWN
end

exit 1
