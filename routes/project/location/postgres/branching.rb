# frozen_string_literal: true

class Clover
  hash_branch(:project_location_postgres_prefix, "branching") do |r|
    pg = @pg
    # view authorizes even the feature-gated 404 path so every branch records
    # an authorization check; the parent Postgres permissions are reused
    authorize("Postgres:view", pg)

    r.is api? do
      # before the flag check, so branching can still be disabled once the flag is off
      r.delete do
        authorize("Postgres:delete", pg)
        if pg.branching_enabled
          DB.transaction do
            pg.update(branching_enabled: false)
            audit_log(pg, "disable_branching")
          end
        else
          no_audit_log
        end
        204
      end

      fail CloverError.new(404, "NotFound", "branching is not enabled for this project") unless @project.get_ff_postgres_branching

      r.post do
        authorize("Postgres:edit", pg)
        if pg.branching_enabled
          no_audit_log
        else
          DB.transaction do
            pg.update(branching_enabled: true)
            audit_log(pg, "enable_branching")
          end
        end
        {enabled: true}
      end

      r.get do
        {enabled: pg.branching_enabled}
      end
    end
  end
end
