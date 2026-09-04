# frozen_string_literal: true

require_relative "spec_helper"

# rubocop:disable RSpec/DescribeClass
# There is no class in this case; the spec verifies DB-level triggers and settings.
RSpec.describe "DML blocker" do
  # rubocop:enable RSpec/DescribeClass
  guarded_tables = {
    pg_aws_ami: {id: SecureRandom.uuid, aws_location_name: "test-region", pg_version: "17", arch: "x64", aws_ami_id: "ami-dml-blocker"},
    pg_gce_image: {gce_image_name: "postgres-dml-blocker", arch: "x64", pg_versions: Sequel.pg_array(["17"])},
  }

  guarded_tables.each do |table, row|
    describe table.to_s do
      let(:guc) { "clickgres.bypass_dml_blocker__#{table}" }

      it "silently drops insert, update and delete when the bypass GUC is off" do
        DB.run "SET LOCAL #{guc} = 'false'".freeze
        expect(DB[table].insert(row)).to be_nil
        expect(DB[table].where(row.slice(*row.keys.first(1))).count).to eq 0

        DB.run "SET LOCAL #{guc} = 'true'".freeze
        DB[table].insert(row)
        DB.run "SET LOCAL #{guc} = 'false'".freeze
        expect(DB[table].where(arch: "x64").update(arch: "arm64")).to eq 0
        expect(DB[table].where(row.slice(*row.keys.first(1))).delete).to eq 0
        expect(DB[table].where(row.slice(*row.keys.first(1))).count).to eq 1
      end

      it "allows DML when the bypass GUC is on" do
        DB.run "SET LOCAL #{guc} = 'true'".freeze
        DB[table].insert(row)
        expect(DB[table].where(row.slice(*row.keys.first(1))).count).to eq 1
        expect(DB[table].where(row.slice(*row.keys.first(1))).delete).to eq 1
      end

      it "has the bypass GUC enabled by default in the test database" do
        expect(DB.get(Sequel.function(:current_setting, guc, true))).to eq "true"
      end
    end
  end

  it "uses REPLICA IDENTITY FULL on publication tables without primary keys" do
    tables = %w[archived_record dns_servers_dns_zones dns_servers_vms seen_dns_records_by_dns_servers]
    relreplident = DB[:pg_class].where(relname: tables).select_hash(:relname, :relreplident)
    expect(relreplident).to eq(tables.to_h { [it, "f"] })
  end
end
