# frozen_string_literal: true

require_relative "../../model"

class PostgresWalListener < Sequel::Model
  one_to_one :strand, key: :id, read_only: true
  many_to_one :resource, class: :PostgresResource, key: :postgres_resource_id

  plugin ResourceMethods, redacted_columns: [:control_client_cert], encrypted_columns: [:control_client_cert_key]
  plugin SemaphoreMethods,
    :initial_provisioning, :reconcile_cr, :refresh_credentials,
    :update_primary, :flush_frontier, :destroy

  module ListenerStatus
    PROVISIONING = "provisioning"
    CONNECTED = "connected"
  end

  # PG role the wal-listener uses for its replication and metadata connections.
  REPLICATION_USER = "ubi_wal_listener"

  # application_name the listener connects with.
  def application_name = ubid

  # Physical replication slot. same as ubid of the listener.
  def slot_name = ubid

  # CN on the client certificate the listener presents to the primary.
  def certificate_common_name = "#{resource.ubid}-listener"

  def connected?
    connection_status == ListenerStatus::CONNECTED
  end

  # The listener's highest durably-accepted LSN ("X/Y" string), or nil if the
  # listener/endpoint is unreachable (caller applies its fail-safe policy).
  def last_accepted_lsn
    control_client&.last_accepted_lsn
  rescue WalListener::ControlClient::Error => e
    Clog.emit("wal-listener control status failed", {ubid:, error: e.message})
    nil
  end

  # (Re)connect the listener's replication stream to the given primary
  def connect(host:, port: nil)
    client = control_client or raise WalListener::ControlClient::Error, "no listener control endpoint"
    client.connect(host:, port:)
  # Cloud errors too: this runs inside the promote step and must not undo it.
  rescue WalListener::ControlClient::Error, Aws::Errors::ServiceError, Seahorse::Client::NetworkingError, Google::Apis::Error, Google::Auth::Error => e
    Clog.emit("wal-listener connect failed; relying on CR-roll re-target", {ubid:, host:, error: e.message})
    nil
  end

  # Decide how a promotion candidate should recover relative to this listener's
  # frontier, given the candidate's own received-LSN (standby_lsn).
  # Returns [mode, floor]:
  #   [:default, nil]    -- the candidate already holds every acked commit : plain pg_promote.
  #   [:listener_dr_tail, floor] -- listener frontier above the candidate. The candidate must replay
  #                         from dr_tail uploaded by the listener to before pg_promote.
  #   [:blocked, nil]    -- the frontier can't be confirmed, yet the last-known frontier LEADS,
  #                         the candidate, OR a transient upload failure. the caller naps +
  #                         retries for human intervention
  def recovery_decision(standby_lsn:)
    accepted_lsn = last_accepted_lsn
    cached_lsn = last_known_accepted_lsn
    listener_invalid = accepted_lsn.nil? || lsn_to_i(accepted_lsn).zero? || (cached_lsn && lsn_gt?(cached_lsn, accepted_lsn))

    # Case 1: Listener LSN not confirmed
    if listener_invalid
      Clog.emit("wal-listener recovery_decision: listener lsn can not be confirmed; blocked", {ubid:, standby_lsn:, accepted_lsn:, cached_lsn:})
      return [:blocked, nil]
    end

    # Case 2: The standby is ahead of live-confirmed listener. Proceed with standby promotion.
    if lsn_gte?(standby_lsn, accepted_lsn)
      Clog.emit("wal-listener recovery_decision: default (standby is ahead of listener)", {ubid:, standby_lsn:, accepted_lsn:, cached_lsn:})
      return [:default, nil]
    end

    # Case 3: The listener ahead of standby and already uploaded.
    if !last_known_uploaded_lsn.nil? && lsn_gte?(last_known_uploaded_lsn, accepted_lsn)
      Clog.emit("wal-listener recovery_decision: listener already uploaded latest LSN; promote standby", {ubid:, standby_lsn:, accepted_lsn:, cached_lsn:, last_known_uploaded_lsn:})
      return [:listener_dr_tail, last_known_uploaded_lsn]
    end

    # Case 4: The listener ahead of standby and needs to upload.
    target_lsn = upload_recovery_tail(from_lsn: standby_lsn)

    # Upload failed to advance the frontier past the standby. Block rather than promote past unrecovered WAL.
    if target_lsn.nil? || target_lsn.empty? || lsn_gte?(standby_lsn, target_lsn)
      Clog.emit("wal-listener recovery_decision: dr-tail delivered nothing (target LSN does not advance past the candidate); blocked rather than promote past unrecovered acked WAL", {ubid:, standby_lsn:, frontier: accepted_lsn, recovery_target_lsn: target_lsn})
      return [:blocked, nil]
    end

    # An upload that stopped early (a failed PUT, or a gap on the listener's disk) would
    # promote below commits the listener acked. Block; the retry resumes the upload.
    unless lsn_gte?(target_lsn, accepted_lsn)
      Clog.emit("wal-listener recovery_decision: dr-tail stopped short of the acked frontier; blocked", {ubid:, standby_lsn:, frontier: accepted_lsn, recovery_target_lsn: target_lsn})
      return [:blocked, nil]
    end

    Clog.emit("wal-listener recovery_decision: listener_dr_tail", {ubid:, standby_lsn:, frontier: accepted_lsn, recovery_target_lsn: target_lsn})
    [:listener_dr_tail, target_lsn]
  end

  # Synchronous flush of the listener's retained tail to Object store
  def upload_recovery_tail(from_lsn: last_known_uploaded_lsn)
    accepted_lsn = last_accepted_lsn
    return nil if accepted_lsn.nil? || accepted_lsn == "0/0"

    client = control_client or raise WalListener::ControlClient::Error, "no listener control endpoint"
    resp = client.upload(from_lsn:, to_lsn: accepted_lsn)

    uploaded_lsn = resp["pushedThroughLsn"]

    if !(uploaded_lsn.nil? || uploaded_lsn.empty?)
      update(last_known_uploaded_lsn: uploaded_lsn)
    end
    uploaded_lsn
  rescue WalListener::ControlClient::Error => e
    Clog.emit("wal-listener upload failed", {ubid:, error: e.message})
    nil
  end

  def lsn_gte?(a, b)
    lsn_to_i(a) >= lsn_to_i(b)
  end

  def lsn_gt?(a, b)
    lsn_to_i(a) > lsn_to_i(b)
  end

  def lsn_to_i(lsn)
    hi, lo = lsn.to_s.split("/")
    raise ArgumentError, "malformed LSN #{lsn.inspect}" unless lo
    (Integer(hi, 16) << 32) + Integer(lo, 16)
  end

  # Build the control-API client from the persisted mTLS client cert and metadata.
  # TODO: Initialize and keep control_client in memory to minimize random failures
  # during failover.
  def control_client
    return nil unless resource.wal_listener_cluster
    ep = begin
      resource.wal_listener_cluster.client.get_wal_listener(name)&.to_h&.dig(:status, :controlEndpoint)
    rescue Kubeclient::HttpError => e
      Clog.emit("wal-listener could not read the control endpoint", {ubid:, error: e.message})
      nil
    end
    return nil if ep.to_s.empty? || control_client_cert.nil? || control_client_cert_key.nil?
    WalListener::ControlClient.new(
      endpoint: ep,
      client_cert: control_client_cert,
      client_key: control_client_cert_key,
      server_ca: resource.ca_certificates,
    )
  end

  # Mint a control-plane mTLS client cert from the per-resource client CA
  def mint_control_client_certificate
    issuer_cert, issuer_key = resource.client_signing_key
    Util.create_certificate(
      subject: "/C=US/O=Ubicloud/CN=#{control_client_common_name}",
      extensions: ["keyUsage=digitalSignature,keyEncipherment", "subjectKeyIdentifier=hash", "extendedKeyUsage=clientAuth"],
      duration: 60 * 60 * 24 * 30 * 6, # ~6 months, matches the resource client leaf
      issuer_cert:,
      issuer_key:,
    ).map(&:to_pem)
  end

  def control_client_cert_needs_refresh?
    return true if control_client_cert.nil?
    OpenSSL::X509::Certificate.new(control_client_cert).not_after < Time.now + (60 * 60 * 24 * 30)
  end
end

# Table: postgres_wal_listener
# Columns:
#  id                         | uuid                     | PRIMARY KEY DEFAULT gen_random_ubid_uuid(897)
#  created_at                 | timestamp with time zone | NOT NULL DEFAULT CURRENT_TIMESTAMP
#  postgres_resource_id       | uuid                     | NOT NULL
#  name                       | text                     | NOT NULL
#  connection_status          | text                     | NOT NULL DEFAULT 'provisioning'::text
#  control_client_common_name | text                     |
#  control_client_cert        | text                     |
#  control_client_cert_key    | text                     |
#  last_known_accepted_lsn    | text                     |
#  last_known_standby_lsn     | text                     |
#  last_known_lsn_at          | timestamp with time zone |
#  last_known_uploaded_lsn    | text                     |
# Indexes:
#  postgres_wal_listener_pkey                       | PRIMARY KEY btree (id)
#  postgres_wal_listener_postgres_resource_id_index | UNIQUE btree (postgres_resource_id)
# Check constraints:
#  connection_status_check | (connection_status = ANY (ARRAY['provisioning'::text, 'connected'::text]))
# Foreign key constraints:
#  postgres_wal_listener_postgres_resource_id_fkey | (postgres_resource_id) REFERENCES postgres_resource(id)
