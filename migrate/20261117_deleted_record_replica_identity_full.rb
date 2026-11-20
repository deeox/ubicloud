# frozen_string_literal: true

# Dated to sort before 20261118_rename_gcp_lssd_families, which updates
# deleted_record. Every partition needs the identity, empty ones included.
Sequel.migration do
  set = ->(db, identity) do
    partitions = db[:pg_inherits]
      .join(:pg_class, oid: :inhrelid)
      .where(inhparent: Sequel.cast("deleted_record", :regclass))
      .select_map(:relname)

    ["deleted_record", *partitions].each do |table|
      db.run "ALTER TABLE #{db.quote_identifier(table)} REPLICA IDENTITY #{identity}"
    end
  end

  up { set.call(self, "FULL") }
  down { set.call(self, "DEFAULT") }
end
