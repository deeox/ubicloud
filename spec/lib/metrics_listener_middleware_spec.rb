# frozen_string_literal: true

require_relative "../spec_helper"
require "rack/lint"
require "rack/mock_request"

RSpec.describe MetricsListenerMiddleware do
  def listener_socket(local_address)
    socket = Object.new
    socket.define_singleton_method(:to_io) { self }
    socket.define_singleton_method(:local_address) { local_address }
    socket
  end

  def simulate(inner_app, url:, socket: nil, method: "GET")
    stack = Rack::Lint.new(described_class.new(Rack::Lint.new(inner_app)))
    opts = {}
    opts["puma.socket"] = socket if socket
    Rack::MockRequest.new(stack).request(method, url, opts)
  end

  # The body must not collide with anything the middleware itself returns, so
  # every delegation assertion can tell "reached the app" from a middleware 404.
  let(:inner_app) { ->(env) { [200, {"content-type" => "text/plain"}, ["app reached"]] } }
  let(:never_called_app) { ->(env) { raise "app must not be reachable on the metrics listener" } }
  let(:metrics_socket) { listener_socket(Addrinfo.tcp("127.0.0.1", described_class::PORT)) }
  let(:app_socket) { listener_socket(Addrinfo.tcp("127.0.0.1", 3000)) }

  it "serves the text exposition on the metrics listener without calling the app" do
    ApiMetrics.observe(handler: "/spec/listener-probe", method: "GET", code: "200", duration: 0.01)
    response = simulate(never_called_app, url: "http://api.example.com/metrics", socket: metrics_socket)
    expect(response.status).to eq 200
    expect(response.headers["content-type"]).to eq Prometheus::Client::Formats::Text::CONTENT_TYPE
    expect(response.body).to include 'handler="/spec/listener-probe"'
  end

  it "passes ordinary paths on the app listener to the app" do
    response = simulate(inner_app, url: "http://api.example.com/project/pj123", socket: app_socket)
    expect(response.status).to eq 200
    expect(response.body).to eq "app reached"
  end

  it "serves nothing but the exposition on the metrics listener, even when the Host header names no port" do
    response = simulate(never_called_app, url: "http://api.example.com/project/pj123", socket: metrics_socket)
    expect(response.status).to eq 404
  end

  it "does not serve the exposition for non-GET requests on the metrics listener" do
    response = simulate(never_called_app, url: "http://api.example.com/metrics", socket: metrics_socket, method: "POST")
    expect(response.status).to eq 404
  end

  it "passes /metrics on the app listener to the app even when the Host header claims the metrics port" do
    response = simulate(inner_app, url: "http://api.example.com:#{described_class::PORT}/metrics", socket: app_socket)
    expect(response.status).to eq 200
    expect(response.body).to eq "app reached"
  end

  it "delegates to the app when no listener socket is present in the env" do
    response = simulate(inner_app, url: "http://api.example.com:#{described_class::PORT}/metrics")
    expect(response.status).to eq 200
    expect(response.body).to eq "app reached"
  end

  it "delegates to the app for non-IP listener sockets" do
    response = simulate(inner_app, url: "http://api.example.com/metrics", socket: listener_socket(Addrinfo.unix("/tmp/clover-spec.sock")))
    expect(response.status).to eq 200
    expect(response.body).to eq "app reached"
  end

  it "delegates to the app when the listener socket cannot be unwrapped to an IO" do
    unwrappable_socket = Object.new
    unwrappable_socket.define_singleton_method(:to_io) { nil }
    response = simulate(inner_app, url: "http://api.example.com/metrics", socket: unwrappable_socket)
    expect(response.status).to eq 200
    expect(response.body).to eq "app reached"
  end
end
