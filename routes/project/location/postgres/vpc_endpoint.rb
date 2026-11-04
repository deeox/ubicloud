# frozen_string_literal: true

class Clover
  hash_branch(:project_location_postgres_prefix, "vpc-endpoint") do |r|
    pg = @pg
    # view authorizes even the feature-gated 404 path so every branch records
    # an authorization check; the parent Postgres permissions are reused
    authorize("Postgres:view", pg)
    fail CloverError.new(404, "NotFound", "VPC endpoints are not enabled for this project") unless @project.get_ff_postgres_vpc_endpoint

    r.is do
      r.get api? do
        endpoints = pg.vpc_endpoints_dataset.eager({postgres_resource: :location}, :private_dns_zone, :aws_resource, :gcp_resource, :semaphores).order(:created_at).all
        {items: Serializers::PostgresVpcEndpoint.serialize(endpoints), count: endpoints.count}
      end

      r.post do
        authorize("Postgres:edit", pg)
        handle_validation_failure("postgres/show") { @page = "networking" }

        service_name = typecast_params.nonempty_str!("service_name")
        private_dns_zone = typecast_params.nonempty_str("private_dns_zone")
        dns_records = if api?
          typecast_params.array(:nonempty_str, "dns_records")
        else
          typecast_params.nonempty_str("dns_records")&.split
        end

        ve = DB.transaction do
          ve = Prog::Postgres::PostgresVpcEndpointNexus.assemble(pg.id, service_name:, private_dns_zone:, dns_records:).subject
          audit_log(ve, "create", pg)
          ve
        end

        if api?
          Serializers::PostgresVpcEndpoint.serialize(ve)
        else
          flash["notice"] = "VPC endpoint is being created"
          r.redirect pg, "/networking"
        end
      end
    end

    r.on :ubid_uuid do |id|
      ve = pg.vpc_endpoints_dataset[id:]
      check_found_object(ve)

      r.delete true do
        authorize("Postgres:edit", pg)
        DB.transaction do
          ve.incr_destroy
          audit_log(ve, "destroy")
        end

        if web?
          flash["notice"] = "VPC endpoint is being deleted"
          r.redirect pg, "/networking"
        else
          204
        end
      end

      r.is do
        r.get api? do
          Serializers::PostgresVpcEndpoint.serialize(ve)
        end

        # private_dns_zone "" detaches the zone; a key left out is unchanged.
        r.patch api? do
          authorize("Postgres:edit", pg)
          zone = typecast_params.str("private_dns_zone")
          dns_records = typecast_params.array(:nonempty_str, "dns_records")

          if zone == ""
            fail Validation::ValidationFailed.new({dns_records: "DNS records need a private DNS zone"}) if dns_records
            DB.transaction do
              ve.request_private_dns_zone_detach
              audit_log(ve, "update")
            end
          elsif zone
            DB.transaction do
              ve.attach_private_dns_zone(zone, dns_records)
              audit_log(ve, "update")
            end
          elsif dns_records
            DB.transaction do
              ve.replace_dns_records(dns_records)
              audit_log(ve, "update")
            end
          else
            no_audit_log
          end

          Serializers::PostgresVpcEndpoint.serialize(ve.reload)
        end
      end

      r.post "refresh" do
        authorize("Postgres:edit", pg)
        DB.transaction do
          ve.incr_refresh_state
          audit_log(ve, "update")
        end

        if api?
          Serializers::PostgresVpcEndpoint.serialize(ve)
        else
          flash["notice"] = "The VPC endpoint is being checked again"
          r.redirect pg, "/networking"
        end
      end

      r.web do
        # Attaches a zone to an endpoint without one, or replaces the
        # records of its current zone; the API does the same through PATCH.
        r.post "private-dns" do
          authorize("Postgres:edit", pg)
          handle_validation_failure("postgres/show") { @page = "networking" }
          zone = typecast_params.nonempty_str!("private_dns_zone")
          dns_records = typecast_params.nonempty_str("dns_records")&.split
          DB.transaction do
            ve.attach_private_dns_zone(zone, dns_records)
            audit_log(ve, "update")
          end

          flash["notice"] = "Private DNS is being applied to the VPC endpoint"
          r.redirect pg, "/networking"
        end

        r.post "detach-private-dns" do
          authorize("Postgres:edit", pg)
          handle_validation_failure("postgres/show") { @page = "networking" }
          DB.transaction do
            ve.request_private_dns_zone_detach
            audit_log(ve, "update")
          end

          flash["notice"] = "Private DNS is being removed from the VPC endpoint"
          r.redirect pg, "/networking"
        end
      end
    end
  end
end
