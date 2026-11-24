# frozen_string_literal: true

# The fork registers PG 19 images from the deploy config before this migration
# arrives, so leave existing '19' rows and array entries alone instead of
# colliding with the (aws_location_name, pg_version, arch, family) index.
Sequel.migration do
  up do
    run <<~SQL
      INSERT INTO pg_aws_ami (id, aws_location_name, arch, pg_version, family, aws_ami_id)
      SELECT gen_random_ubid_uuid(474), aws_location_name, arch, '19', family, aws_ami_id
      FROM pg_aws_ami WHERE pg_version = '18'
      ON CONFLICT (aws_location_name, pg_version, arch, family) DO NOTHING;

      UPDATE pg_gce_image SET pg_versions = array_append(pg_versions, '19') WHERE '18' = ANY(pg_versions) AND NOT '19' = ANY(pg_versions);
    SQL
  end

  down do
    run <<~SQL
      DELETE FROM pg_aws_ami WHERE pg_version = '19';

      UPDATE pg_gce_image SET pg_versions = array_remove(pg_versions, '19');
    SQL
  end
end
