# frozen_string_literal: true

require_relative "../model"

class PgWalshadowGceImage < Sequel::Model
  plugin ResourceMethods, etc_type: true
end

# Table: pg_walshadow_gce_image
# Columns:
#  id             | uuid   | PRIMARY KEY
#  gce_image_name | text   | NOT NULL
#  arch           | text   | NOT NULL
#  pg_versions    | text[] | NOT NULL
#  family         | text   | NOT NULL DEFAULT 'ubuntu-2204'::text
# Indexes:
#  pg_walshadow_gce_image_pkey                      | PRIMARY KEY btree (id)
#  pg_walshadow_gce_image_arch_family_index         | UNIQUE btree (arch, family)
#  pg_walshadow_gce_image_arch_gce_image_name_index | UNIQUE btree (arch, gce_image_name)
# Check constraints:
#  pg_walshadow_gce_image_family_check | (family = ANY (ARRAY['ubuntu-2204'::text, 'ubuntu-2604'::text]))
