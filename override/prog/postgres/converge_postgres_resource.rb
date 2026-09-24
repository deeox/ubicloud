# frozen_string_literal: true

class Prog::Postgres::ConvergePostgresResource
  module PrependMethods
    # Create the listener when needed but absent, ahead of super's backup-size
    # gate so the listener is streaming before the gate can nap.
    def start
      Prog::Postgres::PostgresWalListenerNexus.assemble(postgres_resource_id: postgres_resource.id) if postgres_resource.needs_wal_listener? && postgres_resource.wal_listener.nil?
      super
    end

    # Tear the listener down when it is present but no longer needed.
    def prune_servers
      postgres_resource.wal_listener.incr_destroy if !postgres_resource.needs_wal_listener? && postgres_resource.wal_listener
      super
    end

    # Hold convergence open until the listener topology matches the target too.
    def wait_prune_servers
      nap 30 if postgres_resource.wal_listener_needs_convergence?
      super
    end
  end
end
