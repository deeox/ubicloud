# frozen_string_literal: true

class Prog::Postgres::CheckBillingInvariants < Prog::Base
  INTERVAL_SECONDS = 15 * 60
  SAMPLE_SIZE = 20

  STRAND_ID = "ffffffff-ff00-833a-802d-005b0ec86111" # stzzzzzzzz021g0pg0pres1gh3

  DESCRIPTION = "the resource set clickgres-billing reports to the control plane does not match the set that should be billing"

  frame_reader :project_id # set at strand creation, setup.rb's ensure_billing_invariants_strand

  frame_accessor :seen_mismatched_ubids, :paged_ubids

  label def wait
    if project&.billable
      Page.from_tag_parts("PostgresBillingInvariant", "project")&.incr_resolve
    else
      Clog.emit("postgres billing invariant project missing or unbillable", {project_id:})
      Prog::PageNexus.assemble(
        "Postgres billing invariant project #{project_id} is missing or not billable",
        ["PostgresBillingInvariant", "project"], [], resource_id: nil, severity: "warning",
      )
      self.seen_mismatched_ubids = []
      nap INTERVAL_SECONDS
    end

    mismatches = billing_mismatches
    all_ids = mismatches[:over].keys + mismatches[:under]
    # Asymmetric on purpose: two mismatched ticks to page, one clean tick to drop.
    newly_confirmed = all_ids & (seen_mismatched_ubids || [].freeze)
    still_paged = all_ids & (paged_ubids || [].freeze)
    confirmed = (still_paged + newly_confirmed).uniq
    self.seen_mismatched_ubids = all_ids
    self.paged_ubids = confirmed

    if confirmed.empty?
      Page.from_tag_parts("PostgresBillingInvariant", "billing_mismatch")&.incr_resolve
    else
      over = mismatches[:over].slice(*confirmed)
      under = mismatches[:under] & confirmed
      Prog::PageNexus.assemble(
        "Postgres billing mismatch: #{DESCRIPTION} -- #{confirmed.count} resource(s)",
        ["PostgresBillingInvariant", "billing_mismatch"],
        confirmed.first(SAMPLE_SIZE),
        resource_id: nil,
        severity: "warning",
        extra_data: {
          "description" => DESCRIPTION,
          "resources" => confirmed.count,
          "truncated" => confirmed.count > SAMPLE_SIZE,
          "detail" => {"over_billed" => over.first(SAMPLE_SIZE).to_h, "under_billed" => under.first(SAMPLE_SIZE)},
        },
      )
    end

    nap INTERVAL_SECONDS
  end

  def billing_mismatches
    over = (billed_resource_ids - expected_resource_ids).to_h { [UBID.to_ubid(it), over_billed_reason(it)] }
    under = (expected_resource_ids - billed_resource_ids).map { UBID.to_ubid(it) }
    {over:, under:}
  end

  def over_billed_reason(resource_id)
    return "not_postgres" unless UBID.uuid_class_match?(resource_id, PostgresResource)
    pg = resources_by_id[resource_id]
    return "no_resource_row" unless pg
    return "deactivated" if pg.deactivate_requested?
    return "destroying" if pg.destroy_set? || pg.destroying_set?
    "unexplained"
  end

  # Same object-typed-tags/project scope as GET clickgres-billing/postgres-resources
  # (routes/project/clickgres-billing.rb), but any org (has_key?, not with_tag's exact
  # value) and "billed right now" (.active) rather than an arbitrary invoice window.
  def billed_resource_ids
    @billed_resource_ids ||= BillingRecord
      .where(project_id:)
      .where(Sequel.lit("jsonb_typeof(resource_tags) = 'object'"))
      .where(Sequel.pg_jsonb_op(:resource_tags).has_key?("chc_org_id"))
      .active
      .exclude(Sequel.function(:isempty, :span))
      .select_map(:resource_id).to_set
  end

  def project
    @project ||= Project[project_id]
  end

  def expected_resource_ids
    @expected_resource_ids ||= resources_by_id.each_value.filter_map do |pg|
      next unless PostgresResource::RUNNING_STRAND_LABELS.include?(pg.strand&.label)
      next if pg.initial_provisioning_set?
      next if pg.deactivate_requested? || pg.destroy_set? || pg.destroying_set?
      pg.id if pg.tags.any? { it["key"] == "chc_org_id" }
    end.to_set
  end

  def resources_by_id
    @resources_by_id ||= PostgresResource.where(project_id:)
      .eager(:semaphores, :strand).all.to_h { [it.id, it] }
  end
end
