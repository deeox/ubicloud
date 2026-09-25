# frozen_string_literal: true

require "net/http"
require "json"
require "openssl"

# Client for the wal-g listener's control HTTP/mTLS API
class WalListener::ControlClient
  class Error < StandardError; end

  DEFAULT_CONTROL_PORT = 8444

  def initialize(endpoint:, client_cert:, client_key:, server_ca:, open_timeout: 5, read_timeout: 30)
    host, port = endpoint.to_s.split(":", 2)
    raise Error, "blank listener control endpoint" if host.to_s.empty?
    @host = host
    parsed_port = port.to_s.empty? ? 0 : Integer(port)
    @port = parsed_port.zero? ? DEFAULT_CONTROL_PORT : parsed_port
    @client_cert = client_cert
    @client_key = client_key
    @server_ca = server_ca
    @open_timeout = open_timeout
    @read_timeout = read_timeout
  end

  # The listener's highest durably-fsync'd LSN (what it ACKs to the primary as
  # flush_lsn) as a "X/Y" string, or nil if absent.
  def last_accepted_lsn
    status["lastAcceptedLsn"]
  end

  def status
    get("/v1/status")
  end

  # Ask the listener to deliver its buffered tail WAL to <prefix>/dr-tail in
  # Wal archive object store and drop the promote-gate marker = to_lsn. Returns the parsed response
  # ({"pushedThroughLsn", "segments"}).
  def upload(from_lsn:, to_lsn:)
    post("/v1/upload", {
      fromLsn: from_lsn,
      toLsn: to_lsn,
    })
  end

  # Tell the listener to (re)connect its replication stream to the given primary
  def connect(host:, port: nil)
    post("/v1/connect", {host:, port: port.to_s})
  end

  private

  def get(path)
    request(Net::HTTP::Get.new(path))
  end

  def post(path, body)
    req = Net::HTTP::Post.new(path, "Content-Type" => "application/json")
    req.body = JSON.generate(body)
    request(req)
  end

  def request(req)
    http = Net::HTTP.new(@host, @port)
    http.use_ssl = true
    http.open_timeout = @open_timeout
    http.read_timeout = @read_timeout
    http.cert = OpenSSL::X509::Certificate.new(@client_cert)
    http.key = OpenSSL::PKey.read(@client_key)
    http.cert_store = ca_store
    http.verify_mode = OpenSSL::SSL::VERIFY_PEER
    # The listener's server cert is issued to the resource identity, not to the
    # host we dial. Identity still comes from the chain: the cert must be signed by this
    # resource's own CA, and the listener in turn only accepts our client cert.
    http.verify_hostname = false

    resp = http.request(req)
    unless resp.code.to_i.between?(200, 299)
      raise Error, "#{req.method} #{req.path}: HTTP #{resp.code}: #{resp.body.to_s[0, 500]}"
    end
    resp.body.to_s.empty? ? {} : JSON.parse(resp.body)
  rescue Error
    raise
  rescue => e
    raise Error, "wal-listener control #{req.method} #{req.path} -> #{@host}:#{@port}: #{e.class}: #{e.message}"
  end

  def ca_store
    pems = @server_ca.to_s.scan(/-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----/m)
    if pems.empty?
      raise Error, "wal-listener control server CA bundle is empty; nothing to verify #{@host}:#{@port} against"
    end

    store = OpenSSL::X509::Store.new
    pems.each do |pem|
      store.add_cert(OpenSSL::X509::Certificate.new(pem))
    rescue OpenSSL::X509::CertificateError => e
      raise Error, "wal-listener control server CA bundle has an unparseable certificate: #{e.message}"
    end
    store
  end
end
