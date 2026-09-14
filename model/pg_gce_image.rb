# frozen_string_literal: true

require_relative "../model"

class PgGceImage < Sequel::Model
  plugin ResourceMethods, etc_type: true
end

# Table: pg_gce_image
# Columns:
#  id             | uuid   | PRIMARY KEY DEFAULT gen_random_ubid_uuid(474)
#  gce_image_name | text   | NOT NULL
#  arch           | text   | NOT NULL
#  pg_versions    | text[] | NOT NULL
#  family         | text   | NOT NULL DEFAULT 'ubuntu-2204'::text
# Indexes:
#  pg_gce_image_pkey                      | PRIMARY KEY btree (id)
#  pg_gce_image_arch_gce_image_name_index | UNIQUE btree (arch, gce_image_name)
<<<<<<< HEAD
# Triggers:
#  block_dml_silently | BEFORE INSERT OR DELETE OR UPDATE ON pg_gce_image FOR EACH ROW EXECUTE FUNCTION clickgres_silent_dml_blocker()
=======
# Check constraints:
#  pg_gce_image_family_check | (family = ANY (ARRAY['ubuntu-2204'::text, 'ubuntu-2604'::text]))
>>>>>>> 398cad387ce9154c919fd967065a199c676f94cf
