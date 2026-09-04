# frozen_string_literal: true

Sequel.migration do
  up do
    # Create DML Blocker trigger on pg_gce_image table
    run <<-SQL
      DROP TRIGGER IF EXISTS block_dml_silently ON pg_gce_image;

      CREATE TRIGGER block_dml_silently
      BEFORE INSERT OR UPDATE OR DELETE ON pg_gce_image
      FOR EACH ROW
      EXECUTE FUNCTION clickgres_silent_dml_blocker();
    SQL
  end

  down do
    # Drop trigger
    run "DROP TRIGGER IF EXISTS block_dml_silently ON pg_gce_image"
  end
end
