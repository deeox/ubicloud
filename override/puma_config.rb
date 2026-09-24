# frozen_string_literal: true

# simplecov:disable
# Additive puma config, not an Overrider replacement or a standalone config:
# loaded after puma_config.rb via a second -C to add the metrics listener bind.
bind "tcp://0.0.0.0:#{ENV.fetch("METRICS_PORT", "9394")}"
rackup File.expand_path("config.ru", __dir__)
# simplecov:enable
