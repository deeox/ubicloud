# frozen_string_literal: true

require "forwardable"

# Provisions and reconciles a wal-listener for a SYNC_WAL_LISTENER Postgres resource.
class Prog::Postgres::PostgresWalListenerNexus < Prog::Base
  subject_is :postgres_wal_listener

  extend Forwardable

  def_delegators :postgres_wal_listener, :resource

  def self.assemble(postgres_resource_id:)
    DB.transaction do
      resource = PostgresResource[postgres_resource_id]
      fail "No existing PostgresResource" unless resource
      fail "wal listener already exists for this PostgresResource" if resource.wal_listener

      # matches k8s pod name.
      name = "#{resource.ubid}-listener"
      listener = PostgresWalListener.create(
        postgres_resource_id: resource.id,
        name:,
      )

      Strand.create_with_id(listener, prog: "Postgres::PostgresWalListenerNexus", label: "start")
    end
  end

  def before_run
    when_destroy_set? do
      hop_destroy unless strand.label == "destroy"
    end
  end

  label def start
    register_deadline("wait", 10 * 60, message: "finish provisioning")
    postgres_wal_listener.incr_initial_provisioning
    hop_open_firewall
  end

  # Open the tenant's internal firewall so the listener pods
  # can reach the primary's replication port
  label def open_firewall
    cidrs = resource.wal_listener_cluster&.egress_cidr.to_s.split(",").map(&:strip).reject(&:empty?)
    if cidrs.empty?
      Clog.emit("wal-g operator egress CIDR not configured; skipping firewall open", {ubid: postgres_wal_listener.ubid})
    elsif (fw = resource.internal_firewall)
      cidrs.each do |cidr|
        ensure_firewall_rule(fw, cidr, 5432)
      end
    end

    hop_issue_credentials
  end

  # Mint the mTLS client cert/key the listener needs to stream from the primary.
  label def issue_credentials
    decr_refresh_credentials

    # Mint + persist the control-plane mTLS client cert
    cn = "#{resource.ubid}-control"
    postgres_wal_listener.control_client_common_name = cn
    cert, key = postgres_wal_listener.mint_control_client_certificate
    postgres_wal_listener.update(control_client_common_name: cn, control_client_cert: cert, control_client_cert_key: key)

    hop_create_slot
  end

  # Pre-create the listener's physical replication slot on the primary.
  label def create_slot
    # The slot lives on the primary, so there has to be one. During a failover the
    # old representative is cleared before the promoted server takes the flag, and
    # update_primary re-enters here inside that window.
    unless resource.representative_server
      Clog.emit("wal-listener create_slot: no representative server yet, waiting", {ubid: postgres_wal_listener.ubid, resource_ubid: resource.ubid})
      nap 5
    end

    reserve_listener_slot_if_null
    # Update every server's pg_hba/pg_ident to admit the listener, standbys included.
    resource.server_incr("configure")
    hop_write_secret
  end

  # Reserve the listener's physical slot when its restart_lsn is NULL: drop the
  # unreserved (inactive) slot and recreate it with immediately_reserve=true.
  def reserve_listener_slot_if_null
    srv = resource.representative_server
    slot = postgres_wal_listener.slot_name
    restart_lsn = srv.run_query(DB["SELECT restart_lsn::text FROM pg_replication_slots WHERE slot_name = :s", s: slot]).chomp
    return unless restart_lsn.empty?
    Clog.emit("wal-listener slot has a NULL restart_lsn; recreating it reserved", {ubid: postgres_wal_listener.ubid, resource_ubid: resource.ubid, slot:})
    srv.run_query(DB["SELECT pg_drop_replication_slot(:s) FROM pg_replication_slots WHERE slot_name = :s AND NOT active", s: slot])
    srv.run_query(DB["SELECT pg_create_physical_replication_slot(:s, true) WHERE NOT EXISTS (SELECT 1 FROM pg_replication_slots WHERE slot_name = :s)", s: slot])
  end

  label def write_secret
    nap_unless_operator_configured
    grant_timeline_s3_access

    replication_client_cert, replication_client_key = create_client_certificate
    string_data = {
      # Replication path certs
      "client.crt" => replication_client_cert,
      "client.key" => replication_client_key,
      "server-ca.crt" => resource.ca_certificates,

      # Control path certs
      "control-server.crt" => resource.server_cert,
      "control-server.key" => resource.server_cert_key,
      "client-ca.crt" => resource.client_ca_certificates,
    }
    cluster_client.apply_secret(name: secret_name, string_data:)

    hop_write_cr
  end

  label def write_cr
    decr_reconcile_cr
    nap_unless_operator_configured

    cluster_client.apply_wal_listener(name: postgres_wal_listener.name, spec: cr_spec)

    hop_wait_pod_running
  end

  label def wait_pod_running
    nap_unless_operator_configured

    wr = cluster_client.get_wal_listener(postgres_wal_listener.name)
    phase = wr&.to_h&.dig(:status, :phase)
    # PendingUpgrade is a ready pod on the old revision that may not move yet.
    if ["Running", "PendingUpgrade"].include?(phase)
      hop_wait_connected
    end

    Clog.emit("Waiting for wal listener pod to be Running", {ubid: postgres_wal_listener.ubid, phase:})
    nap 10
  end

  # Admit to the quorum when the listener's row is present in the primary's
  label def wait_connected
    unless streaming?
      # The listener counts as connected but isn't streaming (it couldn't follow the new
      # primary). Mark it provisioning and reconfigure every server, so they drop it from
      # synchronous_standby_names and commits stop waiting on it.
      if postgres_wal_listener.connected?
        postgres_wal_listener.update(connection_status: PostgresWalListener::ListenerStatus::PROVISIONING)
        resource.server_incr("configure")
      end

      # Self-heal a NULL restart_lsn slot after a failover.
      reserve_listener_slot_if_null

      # Validate listener collection.
      postgres_wal_listener.connect(host: resource.representative_server.vm.ip4_string)
      # Converge the operator - push the updated spec to the cluster to trigger the
      # pod re-configuration if needed.
      cluster_client.apply_wal_listener(name: postgres_wal_listener.name, spec: cr_spec)
      nap 10
    end

    postgres_wal_listener.update(connection_status: PostgresWalListener::ListenerStatus::CONNECTED)
    # Standbys carry the listener's quorum too, for their next promote.
    resource.server_incr("configure")
    hop_wait_synchronized
  end

  def streaming?
    query = DB["SELECT state FROM pg_stat_replication WHERE application_name = :name", name: postgres_wal_listener.application_name]
    resource.representative_server&.run_query(query) == "streaming"
  end

  label def wait_synchronized
    query = DB["SELECT sync_state FROM pg_stat_replication WHERE application_name = :name", name: postgres_wal_listener.application_name]
    sync_state = resource.representative_server.run_query(query).chomp
    hop_wait if ["quorum", "sync"].include?(sync_state)

    nap 10
  end

  label def wait
    decr_initial_provisioning

    # Primary unavailable : force the tail durable
    when_flush_frontier_set? do
      decr_flush_frontier
      postgres_wal_listener.upload_recovery_tail
      nap 2
    end

    cache_replication_lsns

    when_reconcile_cr_set? do
      register_deadline("wait", 10 * 60, message: "reconcile its custom resource")
      hop_write_cr
    end

    when_update_primary_set? do
      register_deadline("wait", 10 * 60, message: "repoint to the new primary")
      hop_update_primary
    end

    when_refresh_credentials_set? do
      hop_issue_credentials
    end

    # Rotate the persisted control client cert on the resource cert to-expiry cadence.
    hop_issue_credentials if postgres_wal_listener.control_client_cert_needs_refresh?

    nap 30
  end

  label def update_primary
    decr_update_primary

    # A listener already streaming from the new primary stays in the quorum. Resetting it
    # here would drop the only sync acker until wait_connected.
    postgres_wal_listener.update(connection_status: PostgresWalListener::ListenerStatus::PROVISIONING) unless streaming?
    # Re-create the listener's slot (WAL reserved) on the NEW primary: the
    # promoted server has no <ubid>_listener slot.
    hop_create_slot
  end

  label def destroy
    decr_destroy
    register_deadline(nil, 10 * 60, message: "finish destroying")

    if operator_configured?
      # delete_* swallow not-found, so this is idempotent.
      cluster_client.delete_wal_listener(postgres_wal_listener.name)
      cluster_client.delete_secret(secret_name)
    end

    timeline = resource.timeline
    timeline.revoke_listener_s3_bucket_access if !resource.destroying_set? && timeline&.blob_storage

    hop_wait_pod_deleted
  end

  label def wait_pod_deleted
    nap 5 if operator_configured? && cluster_client.get_wal_listener(postgres_wal_listener.name)
    hop_drop_slot
  end

  # Drop the listener's physical replication slot on the primary, then delete the row.
  label def drop_slot
    primary = resource.representative_server unless resource.destroying_set?

    if primary
      slot = postgres_wal_listener.slot_name
      begin
        primary.run_query(DB["SELECT pg_drop_replication_slot(:s) FROM pg_replication_slots WHERE slot_name = :s AND NOT active", s: slot])
        remaining = primary.run_query(DB["SELECT 1 FROM pg_replication_slots WHERE slot_name = :s", s: slot]).chomp
      # The slot may still be active as the operator drop is async and doesn't guarantee drop order.
      # Retry until the slot is dropped.
      rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS => e
        Clog.emit("wal-listener drop_slot failed, retrying", {ubid: postgres_wal_listener.ubid, slot:, error: e.message})
        nap 2
      end
      nap 2 unless remaining.empty?
    end

    postgres_wal_listener.destroy
    # Drop the listener's pg_hba/pg_ident entries and quorum now that the row is gone.
    resource.server_incr("configure") if primary
    pop "postgres wal listener is deleted"
  end

  # Cache the listener's and standby's flush frontiers from the PRIMARY's
  # pg_stat_replication.
  def cache_replication_lsns
    primary = resource.representative_server
    return unless primary

    query = DB["SELECT application_name, flush_lsn::text FROM pg_stat_replication WHERE flush_lsn IS NOT NULL"]
    csv = primary.run_query(query).chomp
    return if csv.empty?

    listener_name = postgres_wal_listener.application_name
    listener_lsn = nil
    standby_lsn = nil
    csv.each_line do |line|
      app_name, flush_lsn = line.chomp.split(",", 2)
      next if flush_lsn.to_s.empty?
      if app_name == listener_name
        listener_lsn = flush_lsn
      else
        # The non-listener row(s) are the streaming standby.
        standby_lsn ||= flush_lsn
      end
    end

    # Only cache a COMPLETE sample (both frontiers seen in the same snapshot).
    return if listener_lsn.nil? || standby_lsn.nil?

    postgres_wal_listener.update(
      last_known_accepted_lsn: listener_lsn,
      last_known_standby_lsn: standby_lsn,
      last_known_lsn_at: Time.now,
    )
  rescue Sshable::SshError, *Sshable::SSH_CONNECTION_ERRORS => e
    Clog.emit("wal-listener lsn cache update failed", {ubid: postgres_wal_listener.ubid, error: e.message})
  end

  # Render the WalListener pod parameters spec.
  def cr_spec
    primary = resource.representative_server
    {
      postgresUbid: resource.ubid,
      credentialsSecretRef: secret_name,
      primary: {
        host: primary.vm.ip4_string,
        port: 5432,
        user: PostgresWalListener::REPLICATION_USER,
        slotName: postgres_wal_listener.slot_name,
        applicationName: postgres_wal_listener.application_name,
      },
      control: {
        # The port the listener serves its control API on, and the one
        # ControlClient dials by default -- they have to be the same number.
        port: WalListener::ControlClient::DEFAULT_CONTROL_PORT,
        clientCN: postgres_wal_listener.control_client_common_name,
      },
      objectStore: object_store_spec(primary.timeline),
      # The operator derives the resource envelope from the primary's writer vCPU
      # count (it replaced the old primaryTier string).
      size: {
        writerVCpu: Option::POSTGRES_SIZE_OPTIONS.fetch(resource.target_vm_size).vcpu_count,
      },
      # Inverted vs the old `zone` pin: the operator takes AZs to AVOID (hard
      # anti-affinity) so the listener lands away from the primary and standby.
      placement: {
        zoneDenyList: listener_zone_deny_list,
      },
    }
  end

  # Object store DR-tail destination. `prefix` carries NO scheme -- the
  # operator prepends s3:// or gs://.
  def object_store_spec(timeline)
    return {} unless timeline&.blob_storage

    if timeline.location.gcp?
      # No endpoint: a set one puts the listener's GCS client in emulator
      # mode, which skips authentication.
      {provider: "gcs", prefix: timeline.ubid.to_s}
    else
      {
        provider: "s3",
        prefix: timeline.ubid.to_s,
        region: timeline.location.name,
        endpoint: timeline.blob_storage_endpoint,
        forcePathStyle: true,
      }
    end
  end

  # Zones of the primary and current active standby, as the cluster's node
  # labels carry them: physical AZ IDs on EKS, zone names on GKE. Operator
  # would use this to place the listener to a node in different zone.
  def listener_zone_deny_list
    return [] if resource.location.metal?

    primary = resource.representative_server

    # Take only one fully synchronized standby into account.
    # Take the oldest standby if several synchronized exist, under assumption
    # that under scaling or recycling condition the oldest standby is the active
    # one as long as it's still in sync.
    standby = resource.servers
      .select { it.standby? && it.synchronization_status == "ready" }
      .min_by(&:created_at)

    computed = computed_zone_deny_list(primary, standby)
    return computed if placement_safe_to_change?(primary, standby)

    # Mid-failover: re-apply whatever placement the CR already carries instead of a
    # recomputed one.
    pinned = applied_zone_deny_list || computed

    # Emit log when pinning prevented listener move.
    if pinned.sort != computed.sort
      Clog.emit("wal-listener placement pinned: not rescheduling the pod while the cluster is degraded", {
        ubid: postgres_wal_listener.ubid,
        resource_ubid: resource.ubid,
        pinned_zone_deny_list: pinned,
        computed_zone_deny_list: computed,
        ongoing_failover: resource.ongoing_failover?,
      })
    end
    pinned
  rescue Kubeclient::HttpError, Aws::Errors::ServiceError, Google::Apis::Error, Google::Auth::Error => e
    # Retry until deny-list placement is valid.
    Clog.emit("wal-listener zone_deny_list computation failed, retrying", {ubid: postgres_wal_listener.ubid, resource_ubid: resource.ubid, error: e.message})
    nap 5
  end

  # Do not allow moving listener to a different Az during failover.
  def placement_safe_to_change?(primary, standby)
    return false if resource.ongoing_failover?
    return false unless standby&.synchronization_status == "ready"

    [primary, standby].none? { |server| server.display_state == "unavailable" }
  end

  # nil when there is no CR yet or it can't be read; the caller then uses the computed list.
  def applied_zone_deny_list
    wr = cluster_client.get_wal_listener(postgres_wal_listener.name)
    return nil if wr.nil?

    list = wr.to_h.dig(:spec, :placement, :zoneDenyList)
    list.nil? ? [] : list.map(&:to_s)
  rescue Kubeclient::HttpError => e
    Clog.emit("wal-listener could not read the applied zone deny list", {ubid: postgres_wal_listener.ubid, error: e.message})
    nil
  end

  # Deny the primary's AZ first, then the standby's only if the pool can still
  # place the pod.
  def computed_zone_deny_list(primary, standby)
    cluster_zones = resource.wal_listener_cluster&.zones.to_s.split(",").map(&:strip).reject(&:empty?)
    primary_zone = primary && server_zone_id(primary)
    standby_zone = standby && server_zone_id(standby)

    deny = [primary_zone].compact
    # With no pool configured there is nothing to measure the deny list against,
    # so fall back to denying both and let the operator place what it can.
    return (deny | [standby_zone].compact).uniq.sort if cluster_zones.empty?

    remaining = cluster_zones - deny
    return [] if remaining.empty?

    # One AZ left: denying the standby too would leave the pod Pending forever,
    # which costs the second acker outright and is strictly worse than sharing an
    # AZ with the standby.
    return deny.uniq.sort if remaining.size == 1

    (deny | [standby_zone].compact).uniq.sort
  end

  # Zone of a server's VM in the form the cluster's node labels use.
  def server_zone_id(server)
    return nil unless server.vm

    location = resource.location
    if location.gcp?
      return nil unless (gcp_resource = server.vm.vm_gcp_resource)
      return "#{location.name.delete_prefix("gcp-")}-#{gcp_resource.location_az.az}"
    end

    # Physical AZ ID on AWS, resolved from the subnet AZ letter.
    az = server.vm.nics.first&.nic_aws_resource&.subnet_az
    return nil unless az

    zone_id = LocationAz.where(location_id: resource.location.id, az:).get(:zone_id)
    return zone_id unless zone_id.nil? || zone_id.empty?

    Clog.emit("wal-listener zone_deny_list: no zone_id for AZ, dropping it from the deny list; the listener may co-locate with this server", {
      ubid: postgres_wal_listener.ubid,
      resource_ubid: resource.ubid,
      server_ubid: server.ubid,
      az:,
      location: resource.location.name,
    })
    nil
  end

  def ensure_firewall_rule(firewall, cidr, port)
    port_range = Sequel.pg_range(port..port)
    typed_cidr = DB.typecast_value(:cidr, cidr)
    exists = firewall.firewall_rules_dataset.where(cidr: typed_cidr, port_range:).count > 0
    return if exists

    firewall.insert_firewall_rule(cidr, port_range, description: "wal-g listener egress")
  end

  def secret_name
    "wal-listener-#{resource.ubid}-secrets"
  end

  # Let the listener's cluster principal write the dr-tail lane of the resource's
  # timeline bucket.
  def grant_timeline_s3_access
    timeline = resource.timeline
    return unless timeline&.blob_storage

    timeline.grant_listener_s3_bucket_access
  end

  def operator_configured?
    !resource.wal_listener_cluster.nil?
  end

  # Wait until operator configured.
  def nap_unless_operator_configured
    return if operator_configured?

    Clog.emit("wal-g operator cluster not configured; napping", {ubid: postgres_wal_listener.ubid})
    nap 60
  end

  def cluster_client
    resource.wal_listener_cluster.client
  end

  def create_client_certificate
    issuer_cert, issuer_key = resource.client_signing_key

    Util.create_certificate(
      subject: "/C=US/O=Ubicloud/CN=#{postgres_wal_listener.certificate_common_name}",
      extensions: ["keyUsage=digitalSignature,keyEncipherment", "subjectKeyIdentifier=hash", "extendedKeyUsage=clientAuth"],
      duration: 60 * 60 * 24 * 30 * 6, # ~6 months
      issuer_cert:,
      issuer_key:,
    ).map(&:to_pem)
  end
end
