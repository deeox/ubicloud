# frozen_string_literal: true

class Clover
  hash_branch(:project_location_prefix, "storage-plan") do |r|
    r.post api?, NetworkStorage::PLAN_CACHES.keys do |plan|
      authorize("Postgres:create", @project)
      check_visible_location
      # A plan is stored nowhere, so there is nothing to audit.
      no_audit_log
      NetworkStorage.plan(plan, typecast_params, location: @location, project: @project)
    end
  end
end
