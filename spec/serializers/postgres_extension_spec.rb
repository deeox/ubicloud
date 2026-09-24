# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe Serializers::PostgresExtension do
  it "parses an installed and an available-but-not-installed extension" do
    output = <<~CSV.chomp
      plpgsql,1.0,1.0,PL/pgSQL procedural language
      vector,0.8.0,,vector data type and ivfflat and hnsw access methods
    CSV

    expect(described_class.parse(output)).to eq [
      {name: "plpgsql", default_version: "1.0", installed_version: "1.0", installed: true, description: "PL/pgSQL procedural language"},
      {name: "vector", default_version: "0.8.0", installed_version: nil, installed: false, description: "vector data type and ivfflat and hnsw access methods"},
    ]
  end

  it "keeps commas inside a quoted comment in the description" do
    output = %(postgis,3.5.0,,"PostGIS geometry, geography, and raster spatial types and functions")

    expect(described_class.parse(output)).to eq [
      {name: "postgis", default_version: "3.5.0", installed_version: nil, installed: false, description: "PostGIS geometry, geography, and raster spatial types and functions"},
    ]
  end

  it "returns an empty array for no output" do
    expect(described_class.parse("")).to eq []
  end

  it "skips blank lines" do
    expect(described_class.parse("\nplpgsql,1.0,1.0,PL/pgSQL procedural language\n")).to eq [
      {name: "plpgsql", default_version: "1.0", installed_version: "1.0", installed: true, description: "PL/pgSQL procedural language"},
    ]
  end
end
