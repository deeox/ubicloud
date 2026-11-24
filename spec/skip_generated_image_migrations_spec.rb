# frozen_string_literal: true

require_relative "spec_helper"
require_relative "../lib/skip_generated_image_migrations"
require "tmpdir"

RSpec.describe SkipGeneratedImageMigrations do
  let(:dir) { Dir.mktmpdir }
  let(:opts) { {table: :skip_generated_image_migrations_spec_migrations} }

  before do
    File.write(File.join(dir, "20990101_generated.rb"), <<~RUBY)
      # frozen_string_literal: true

      # generated-by: update-postgres-images

      raise "generated migration loaded"
    RUBY
    File.write(File.join(dir, "20990102_plain.rb"), <<~RUBY)
      # frozen_string_literal: true

      Sequel.migration do
        change { create_table(:skip_generated_image_migrations_spec) { Integer :n } }
      end
    RUBY
  end

  after { FileUtils.remove_entry(dir) }

  def applied
    DB[opts[:table]].select_order_map(:filename)
  end

  it "records generated image migrations as applied without loading them" do
    Sequel::TimestampMigrator.run(DB, dir, opts)
    expect(applied).to eq %w[20990101_generated.rb 20990102_plain.rb]
    expect(DB.table_exists?(:skip_generated_image_migrations_spec)).to be true
  end

  it "unrecords generated image migrations on the way down without loading them" do
    Sequel::TimestampMigrator.run(DB, dir, opts)
    Sequel::TimestampMigrator.run(DB, dir, opts.merge(target: 0))
    expect(applied).to eq []
    expect(DB.table_exists?(:skip_generated_image_migrations_spec)).to be false
  end

  it "skips a single generated image migration run by path" do
    path = File.join(dir, "20990101_generated.rb")
    Sequel::TimestampMigrator.run_single(DB, path, opts)
    expect(applied).to eq %w[20990101_generated.rb]
    Sequel::TimestampMigrator.run_single(DB, path, opts.merge(direction: :down))
    expect(applied).to eq []
  end

  it "requires upstream migrations that write the image tables to be generated" do
    migrate_dir = File.expand_path("../migrate", __dir__)
    unmarked = Dir.children(migrate_dir).sort.select do |name|
      path = File.join(migrate_dir, name)
      name.match?(/\A2\d{7}_/) && name[0, 8].to_i >= 20260928 &&
        File.read(path).match?(/pg_aws_ami|pg_gce_image/) &&
        !described_class.generated_image_migration?(path)
    end
    # Hand-written upstream migrations touching these tables go here once reviewed.
    reviewed = %w[20261123_register_pg19_images.rb]
    expect(unmarked).to eq reviewed
  end
end
