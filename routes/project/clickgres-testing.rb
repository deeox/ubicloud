# frozen_string_literal: true

class Clover
  hash_branch(:project_prefix, "clickgres-testing") do |r|
    r.on POSTGRES_RESOURCE_NAME_OR_UBID do |pg_name, pg_id|
      filter = pg_name ? {Sequel[:postgres_resource][:name] => pg_name} : {Sequel[:postgres_resource][:id] => pg_id}
      pg = @project.postgres_resources_dataset.first(filter)
      check_found_object(pg)

      r.post api?, ["inject-failure", "inject-standby-failure", "inject-standby-replication-delay", "inject-archival-failure", "inject-listener-restart", "inject-listener-force-delete"] do |path|
        unless ENV["ENABLE_FAILURE_INJECTION"] == "true"
          no_authorization_needed
          raise CloverError.new(403, "Forbidden", "Failure injection is not enabled for this deployment")
        end
        authorize("Postgres:edit", pg)
        case path
        when "inject-failure"
          postgres_inject_failure(pg, typecast_params.nonempty_str!("failure_type"))
        when "inject-standby-failure"
          postgres_inject_standby_failure(pg, typecast_params.pos_int("recover_time"))
        when "inject-standby-replication-delay"
          postgres_inject_standby_replication_delay(pg, typecast_params.pos_int!("delay_ms"), typecast_params.pos_int!("duration"))
        when "inject-archival-failure"
          postgres_inject_archival_failure(pg, typecast_params.pos_int!("duration"))
        when "inject-listener-restart"
          postgres_inject_listener_restart(pg)
        else # "inject-listener-force-delete"
          postgres_inject_listener_force_delete(pg)
        end
      end

      r.post api?, "upgrade-rhizome" do
        authorize("Postgres:edit", pg)
        pg_testing_trigger_upgrade(pg, pg_testing_servers_for_upgrade(pg), "rhizome")
      end

      r.post api?, "upgrade-telemetry" do
        authorize("Postgres:edit", pg)
        pg_testing_trigger_upgrade(pg, pg_testing_servers_for_upgrade(pg), "telemetry")
      end

      r.get api?, "convergence" do
        authorize("Postgres:view", pg)
        no_audit_log

        # #first would skip eager loading.
        pg = @project.postgres_resources_dataset
          .where(Sequel[:postgres_resource][:id] => pg.id)
          .eager(:wal_listener, servers: [:strand, :semaphores, vm: :vm_storage_volumes])
          .all.first
        child_progs = pg.strand.children_dataset.where(exitval: nil).select_map(:prog)

        reasons = []
        reasons << "needs_convergence" if pg.needs_convergence?
        reasons << "servers_not_ready" unless pg.has_enough_ready_servers?
        reasons << "ongoing_failover" if pg.ongoing_failover?
        reasons << "pending_upgrade_rollout" if child_progs.include?("Postgres::TriggerServerUpgrade")
        reasons << "converging" if child_progs.include?("Postgres::ConvergePostgresResource")
        reasons << "servers_busy" unless pg.servers.all? { it.strand.label == "wait" }
        reasons << "wal_listener_not_ready" if pg.wal_listener && pg.wal_listener.strand.label != "wait"

        # PostgresResource and PostgresServer have one_to_one :strand, key: :id —
        # strand.id equals the model's id, so we don't need to load the strand.
        strand_ids = pg.servers.map(&:id) + [pg.id]
        persistent = %w[
          checkup use_different_az ignore_instance_size_mismatch
          storage_auto_scale_action_performed_80 storage_auto_scale_action_performed_85
          storage_auto_scale_action_performed_90 storage_auto_scale_canceled
        ]
        pending = DB[:semaphore].where(strand_id: strand_ids).exclude(name: persistent).select_map(:name).uniq
        reasons << "pending_semaphores" if pending.any?

        {converged: reasons.empty?, reasons:, pending_semaphores: pending}
      end

      # Reports whether each server runs the control plane's current rhizome bundle.
      r.get api?, "rhizome-status" do
        authorize("Postgres:view", pg)
        no_audit_log

        pg_testing_rhizome_status(pg)
      end

      # Reports each server's availability zone, for colocating benchmark clients.
      r.get api?, "availability-zones" do
        authorize("Postgres:view", pg)
        no_audit_log

        pg_servers_availability_zones(pg)
      end
    end
  end
end
