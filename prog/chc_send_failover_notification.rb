# frozen_string_literal: true

# SDK errors get bounded retries; anything else raises so a notifier bug stays visible.
class Prog::ChcSendFailoverNotification < Prog::Base
  frame_reader :resource_ubid, :server_ubid, :mode, :ts_completed

  MAX_ATTEMPTS = 5

  label def start
    ChcNotificationQueue.notify_postgres_failover(resource_ubid:, server_ubid:, mode:, ts_completed:)
    pop "sent"
  rescue Aws::Errors::ServiceError, Seahorse::Client::NetworkingError => ex
    raise if strand.try < MAX_ATTEMPTS
    Clog.emit("chc failover notification failed", Util.exception_to_hash(ex, into: {server_ubid:}))
    pop "gave up after #{MAX_ATTEMPTS} attempts"
  end
end
