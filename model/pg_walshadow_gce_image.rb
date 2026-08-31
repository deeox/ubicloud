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
# Indexes:
#  pg_walshadow_gce_image_pkey                      | PRIMARY KEY btree (id)
#  pg_walshadow_gce_image_arch_gce_image_name_index | UNIQUE btree (arch, gce_image_name)
