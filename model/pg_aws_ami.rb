# frozen_string_literal: true

require_relative "../model"

class PgAwsAmi < Sequel::Model
  plugin ResourceMethods, etc_type: true
end

# Table: pg_aws_ami
# Columns:
#  id                | uuid | PRIMARY KEY
#  aws_location_name | text |
#  aws_ami_id        | text |
#  pg_version        | text |
#  arch              | text | NOT NULL
#  family            | text | NOT NULL DEFAULT 'ubuntu-2204'::text
# Indexes:
<<<<<<< HEAD
#  pg_aws_ami_pkey                                    | PRIMARY KEY btree (id)
#  pg_aws_ami_aws_location_name_pg_version_arch_index | UNIQUE btree (aws_location_name, pg_version, arch)
# Triggers:
#  block_dml_silently | BEFORE INSERT OR DELETE OR UPDATE ON pg_aws_ami FOR EACH ROW EXECUTE FUNCTION clickgres_silent_dml_blocker()
=======
#  pg_aws_ami_pkey                                           | PRIMARY KEY btree (id)
#  pg_aws_ami_aws_location_name_pg_version_arch_family_index | UNIQUE btree (aws_location_name, pg_version, arch, family)
# Check constraints:
#  pg_aws_ami_family_check | (family = ANY (ARRAY['ubuntu-2204'::text, 'ubuntu-2604'::text]))
>>>>>>> 398cad387ce9154c919fd967065a199c676f94cf
