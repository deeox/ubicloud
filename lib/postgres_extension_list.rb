# frozen_string_literal: true

class PostgresExtensionList
  class Unavailable < StandardError; end

  STATEMENT_TIMEOUT = 5

  def initialize(server)
    @server = server
  end

  def fetch
    @server.vm.sshable.start_fresh_session do |session|
      @server.run_query(
        DB[:pg_available_extensions].select(:name, :default_version, :installed_version, :comment).order(:name),
        statement_timeout: STATEMENT_TIMEOUT, session:,
      )
    end
  rescue ::Sshable::SshError, ::Net::SSH::AuthenticationFailed, *::Sshable::SSH_CONNECTION_ERRORS => ex
    Clog.emit("postgres extension listing failed", Util.exception_to_hash(ex, into: {postgres_server_id: @server.ubid}))
    raise Unavailable
  end
end
