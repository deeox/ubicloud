# frozen_string_literal: true

require_relative "../model"

class PgWalshadowRelease < Sequel::Model
  plugin ResourceMethods, etc_type: true
end

# Table: pg_walshadow_release
# Columns:
#  id                    | uuid | PRIMARY KEY
#  walshadow_version     | text | NOT NULL
#  pg_version            | text | NOT NULL
#  arch                  | text | NOT NULL
#  archive_sha256        | text | NOT NULL
#  module_archive_sha256 | text | NOT NULL
# Indexes:
#  pg_walshadow_release_pkey                                    | PRIMARY KEY btree (id)
#  pg_walshadow_release_walshadow_version_pg_version_arch_index | UNIQUE btree (walshadow_version, pg_version, arch)
