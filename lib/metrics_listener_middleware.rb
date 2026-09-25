# frozen_string_literal: true

require "prometheus/client/formats/text"

# Serves the Prometheus text exposition for the ApiMetrics registry, but only
# on the dedicated metrics listener so the scrape endpoint is never reachable
# through the public ingress on the app port. Wired outside the Roda app by
# override/config.ru; the listener itself is bound by override/puma_config.rb.
class MetricsListenerMiddleware
  PORT = Integer(ENV.fetch("METRICS_PORT", "9394"))

  def initialize(app)
    @app = app
  end

  def call(env)
    return @app.call(env) unless metrics_listener?(env)

    if env["PATH_INFO"] == "/metrics" && env["REQUEST_METHOD"] == "GET"
      return [200, {"content-type" => Prometheus::Client::Formats::Text::CONTENT_TYPE}, [ApiMetrics.render]]
    end

    # Never fall through to the app here: the metrics listener is exposed as
    # a cluster Service port, and falling through would serve the whole API on it.
    [404, {"content-type" => "text/plain"}, ["not found"]]
  end

  private

  # SERVER_PORT follows the spoofable Host header. Only puma.socket identifies
  # the metrics listener; without a usable socket, requests reach the app.
  # Keeping the API off the metrics listener relies on Puma supplying this socket.
  # to_io unwraps Puma::MiniSSL::Socket (TLS binds), which lacks local_address.
  def metrics_listener?(env)
    addr = env["puma.socket"]&.to_io&.local_address
    !addr.nil? && addr.ip? && addr.ip_port == PORT
  end
end
