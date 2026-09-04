# frozen_string_literal: true

Sequel.migration do
  up do
    # Create trigger function that silently blocks DML operations
    # unless clickgres.bypass_dml_blocker__<table_name> is set to 'true'
    run <<-SQL
      CREATE OR REPLACE FUNCTION clickgres_silent_dml_blocker()
      RETURNS TRIGGER AS $$
      DECLARE
        bypass_setting TEXT;
      BEGIN
        -- Build table-specific GUC variable name
        bypass_setting := 'clickgres.bypass_dml_blocker__' || TG_TABLE_NAME;
        -- Check if bypass is enabled for this specific table
        IF current_setting(bypass_setting, true) = 'true' THEN
          IF TG_OP = 'DELETE' THEN
            RETURN OLD;
          ELSE
            RETURN NEW;
          END IF;
        END IF;
        -- Silently block the operation by returning NULL
        RETURN NULL;
      END;
      $$ LANGUAGE plpgsql;
    SQL

    # Create trigger on pg_aws_ami table
    run <<-SQL
      DROP TRIGGER IF EXISTS block_dml_silently ON pg_aws_ami;

      CREATE TRIGGER block_dml_silently
      BEFORE INSERT OR UPDATE OR DELETE ON pg_aws_ami
      FOR EACH ROW
      EXECUTE FUNCTION clickgres_silent_dml_blocker();
    SQL
  end

  down do
    # Drop trigger
    run "DROP TRIGGER IF EXISTS block_dml_silently ON pg_aws_ami"

    # Drop function
    run "DROP FUNCTION IF EXISTS clickgres_silent_dml_blocker()"
  end
end
