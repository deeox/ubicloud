# frozen_string_literal: true

require "sequel"
Sequel.extension :migration

# Upstream's generated image migrations rewrite pg_aws_ami and pg_gce_image,
# which this fork populates from the deploy config instead. Header-marked
# files load as a no-op migration, so Sequel records them without running them.
module SkipGeneratedImageMigrations
  GENERATED_HEADER = "# generated-by: update-postgres-images"
  NOOP_MIGRATION = Sequel::SimpleMigration.new.freeze

  def self.generated_image_migration?(path)
    File.foreach(path).first(3).any? { it.chomp == GENERATED_HEADER }
  end

  private

  def load_migration_file(path)
    return super unless SkipGeneratedImageMigrations.generated_image_migration?(path)

    db.log_info("Skipping generated image migration #{File.basename(path)}")
    NOOP_MIGRATION
  end
end

Sequel::TimestampMigrator.prepend(SkipGeneratedImageMigrations)
