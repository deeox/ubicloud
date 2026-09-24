# frozen_string_literal: true

require "csv"

class Serializers::PostgresExtension < Serializers::Base
  def self.serialize_internal(row, options = {})
    name, default_version, installed_version, comment = row

    {
      name:,
      default_version:,
      installed_version:,
      installed: !installed_version.nil?,
      description: comment,
    }
  end

  # Commas in comments rule out a split; psql writes NULL as an empty field.
  def self.parse(output)
    serialize(CSV.parse(output).reject(&:empty?))
  end
end
