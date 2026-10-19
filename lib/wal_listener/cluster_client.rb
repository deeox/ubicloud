# frozen_string_literal: true

require "kubeclient"
require "openssl"
require "http/cookie"

# Kubeclient wrapper for managing WalListener pods.
class WalListener::ClusterClient
  API_GROUP = "wal-listener.pg.clickhouse.com"
  API_VERSION = "v1"
  DEFAULT_NAMESPACE = "wal-listeners"
  RESTART_NONCE_PARAM = "WAL_LISTENER_RESTART_NONCE"

  # endpoint: https URL of the EKS/GKE API server
  # ca_pem:   cluster CA certificate (PEM string)
  # token:    short-lived bearer token, minted per call by the caller
  def initialize(endpoint:, ca_pem:, token:, namespace: DEFAULT_NAMESPACE)
    @endpoint = endpoint
    @namespace = namespace
    @auth_options = {bearer_token: token}
    @ssl_options = {cert_store: build_cert_store(ca_pem), verify_ssl: OpenSSL::SSL::VERIFY_PEER}
  end

  # --- WalListener custom resource (wal-listener.pg.clickhouse.com/v1) ---

  def apply_wal_listener(name:, spec:)
    resource = Kubeclient::Resource.new(
      apiVersion: "#{API_GROUP}/#{API_VERSION}",
      kind: "WalListener",
      metadata: {name:, namespace: @namespace},
      spec:,
    )
    apply(crd_client, "wal_listener", name, resource)
  end

  def get_wal_listener(name)
    crd_client.get_wal_listener(name, @namespace)
  rescue Kubeclient::ResourceNotFoundError
    nil
  end

  # The operator re-creates the pod only once the listener's /validate-shutdown allows it.
  def inject_failure_restart_wal_listener(name, nonce)
    crd_client.merge_patch_wal_listener(name, {spec: {objectStore: {params: {RESTART_NONCE_PARAM => nonce}}}}, @namespace)
  end

  def inject_failure_delete_pod(name)
    core_client.delete_pod(name, @namespace, delete_options: Kubeclient::Resource.new(apiVersion: "v1", kind: "DeleteOptions", gracePeriodSeconds: 0))
  rescue Kubeclient::ResourceNotFoundError
    nil
  end

  def delete_wal_listener(name)
    crd_client.delete_wal_listener(name, @namespace)
  rescue Kubeclient::ResourceNotFoundError
    nil
  end

  # --- Secret (core/v1) ---

  def apply_secret(name:, string_data:)
    resource = Kubeclient::Resource.new(
      apiVersion: "v1",
      kind: "Secret",
      type: "Opaque",
      metadata: {name:, namespace: @namespace},
      stringData: string_data,
    )
    apply(core_client, "secret", name, resource)
  end

  def delete_secret(name)
    core_client.delete_secret(name, @namespace)
  rescue Kubeclient::ResourceNotFoundError
    nil
  end

  private

  # Upsert: create, or merge-patch if it already exists.
  def apply(client, entity, name, resource)
    client.public_send(:"create_#{entity}", resource)
  rescue Kubeclient::HttpError => e
    raise unless e.error_code == 409
    client.public_send(:"merge_patch_#{entity}", name, resource.to_h, @namespace)
  end

  def core_client
    @core_client ||= Kubeclient::Client.new(
      @endpoint, "v1",
      auth_options: @auth_options, ssl_options: @ssl_options,
    )
  end

  def crd_client
    @crd_client ||= Kubeclient::Client.new(
      "#{@endpoint}/apis/#{API_GROUP}", API_VERSION,
      auth_options: @auth_options, ssl_options: @ssl_options,
    )
  end

  def build_cert_store(ca_pem)
    store = OpenSSL::X509::Store.new
    store.add_cert(OpenSSL::X509::Certificate.new(ca_pem))
    store
  end
end
