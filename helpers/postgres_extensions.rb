# frozen_string_literal: true

class Clover
  def postgres_extensions(pg)
    unless pg.display_state == "running"
      raise CloverError.new(400, "InvalidRequest", "Database is not ready yet; available extensions can be read once it is running")
    end

    output = begin
      PostgresExtensionList.new(pg.representative_server).fetch
    rescue PostgresExtensionList::Unavailable
      raise CloverError.new(503, "ServiceUnavailable", "Could not read the available extensions from the database. Please try again in a few moments.")
    end

    {items: Serializers::PostgresExtension.parse(output)}
  end
end
