# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Prog::Postgres::CheckBillingInvariants do
  subject(:nx) { described_class.new(Strand.create_with_id(described_class::STRAND_ID, prog: "Postgres::CheckBillingInvariants", label: "wait", stack: [{"project_id" => project_id}])) }

  let(:project_id) { Project.generate_uuid }
  let(:project) { Project.create_with_id(project_id, name: "invariants") }
  let(:location_id) { Location::HETZNER_FSN1_ID }
  let(:postgres_resource) { create_postgres_resource(project:, location_id:) }
  let(:vcpu_rate_id) { BillingRate.from_resource_properties("PostgresVCpu", "standard-standard", "hetzner-fsn1", false)["id"] }
  let(:storage_rate_id) { BillingRate.from_resource_properties("PostgresStorage", "standard", "hetzner-fsn1", false)["id"] }

  def create_record(rate_id: vcpu_rate_id, amount: 2, slot: "primary-vcpu", tags: nil)
    BillingRecord.create(
      project_id: postgres_resource.project_id, resource_id: postgres_resource.id,
      resource_name: postgres_resource.name, billing_rate_id: rate_id, amount:,
      resource_tags: tags || Sequel.pg_jsonb({"slot" => slot, "chc_org_id" => "org-1"}),
    )
  end

  def matching_records
    create_record(amount: 2, slot: "primary-vcpu")
    create_record(amount: 64, slot: "primary-storage", rate_id: storage_rate_id)
  end

  def settle
    postgres_resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_org_id", "value" => "org-1"}]))
    postgres_resource.strand.update(label: "wait")
  end

  describe "#wait" do
    it "naps without paging when every invariant holds" do
      project
      expect { nx.wait }.to nap(described_class::INTERVAL_SECONDS)
      expect(Page.active.count).to eq 0
    end

    # Round-trip seen_mismatched_ubids through the database between ticks
    # instead of reusing the previous instance's in-memory jsonb, so a broken
    # persistence path (e.g. a missing modified!) would actually fail this
    # example -- at every tick, not just the first.
    def next_tick(prog = nx)
      prog.strand.save_changes
      described_class.new(Strand[described_class::STRAND_ID])
    end

    it "pages with the offending ubids and actionable detail once confirmed" do
      settle
      expect { nx.wait }.to nap(described_class::INTERVAL_SECONDS)
      expect { next_tick.wait }.to nap(described_class::INTERVAL_SECONDS)
      page = Page.from_tag_parts("PostgresBillingInvariant", "billing_mismatch")
      expect(page.details["related_resources"]).to eq [postgres_resource.ubid]
      expect(page.details["description"]).to eq described_class::DESCRIPTION
      expect(page.details["resources"]).to eq 1
      expect(page.details["detail"]["under_billed"]).to eq [postgres_resource.ubid]
      expect(page.details["truncated"]).to be false
      expect(page.summary).to include("billing mismatch", "1 resource(s)")
    end

    it "does not page on the first tick a mismatch appears" do
      settle
      expect { nx.wait }.to nap(described_class::INTERVAL_SECONDS)
      expect(Page.from_tag_parts("PostgresBillingInvariant", "billing_mismatch")).to be_nil
    end

    it "excludes an unconfirmed mismatch from the page detail" do
      settle
      expect { nx.wait }.to nap(described_class::INTERVAL_SECONDS)

      other = create_postgres_resource(project:, location_id:)
      other.update(tags: Sequel.pg_jsonb([{"key" => "chc_org_id", "value" => "org-2"}]))
      other.strand.update(label: "wait")

      expect { next_tick.wait }.to nap(described_class::INTERVAL_SECONDS)
      page = Page.from_tag_parts("PostgresBillingInvariant", "billing_mismatch")
      expect(page.details["resources"]).to eq 1
      expect(page.details["related_resources"]).to eq [postgres_resource.ubid]
      expect(page.details["detail"]["under_billed"]).to eq [postgres_resource.ubid]
    end

    it "pages with an over-billed resource once confirmed" do
      settle
      matching_records
      postgres_resource.incr_destroy
      expect { nx.wait }.to nap(described_class::INTERVAL_SECONDS)
      expect { next_tick.wait }.to nap(described_class::INTERVAL_SECONDS)
      page = Page.from_tag_parts("PostgresBillingInvariant", "billing_mismatch")
      expect(page.details["detail"]["over_billed"]).to eq({postgres_resource.ubid => "destroying"})
    end

    it "resolves rather than staying stale on a full turnover" do
      settle
      expect { nx.wait }.to nap(described_class::INTERVAL_SECONDS)
      tick2 = next_tick
      expect { tick2.wait }.to nap(described_class::INTERVAL_SECONDS)
      page = Page.from_tag_parts("PostgresBillingInvariant", "billing_mismatch")
      expect(page.details["related_resources"]).to eq [postgres_resource.ubid]

      matching_records
      other = create_postgres_resource(project:, location_id:)
      other.update(tags: Sequel.pg_jsonb([{"key" => "chc_org_id", "value" => "org-2"}]))
      other.strand.update(label: "wait")

      tick3 = next_tick(tick2)
      expect { tick3.wait }.to nap(described_class::INTERVAL_SECONDS)
      expect(page.reload.resolve_set?).to be true

      expect { next_tick(tick3).wait }.to nap(described_class::INTERVAL_SECONDS)
      page2 = Page.from_tag_parts("PostgresBillingInvariant", "billing_mismatch")
      expect(page2.details["related_resources"]).to eq [other.ubid]
    end

    it "drops a resource from an active page as soon as it stops mismatching, without a quiet tick" do
      settle
      other = create_postgres_resource(project:, location_id:)
      other.update(tags: Sequel.pg_jsonb([{"key" => "chc_org_id", "value" => "org-2"}]))
      other.strand.update(label: "wait")

      expect { nx.wait }.to nap(described_class::INTERVAL_SECONDS)
      tick2 = next_tick
      expect { tick2.wait }.to nap(described_class::INTERVAL_SECONDS)
      page = Page.from_tag_parts("PostgresBillingInvariant", "billing_mismatch")
      expect(page.details["related_resources"].sort).to eq [postgres_resource.ubid, other.ubid].sort

      matching_records # only postgres_resource clears; other stays under-billed
      expect { next_tick(tick2).wait }.to nap(described_class::INTERVAL_SECONDS)
      expect(page.reload.resolve_set?).to be false
      expect(page.details["related_resources"]).to eq [other.ubid]
    end

    it "resolves a confirmed page once the mismatch clears" do
      settle
      expect { nx.wait }.to nap(described_class::INTERVAL_SECONDS)
      tick2 = next_tick
      expect { tick2.wait }.to nap(described_class::INTERVAL_SECONDS)
      page = Page.from_tag_parts("PostgresBillingInvariant", "billing_mismatch")
      matching_records
      expect { next_tick(tick2).wait }.to nap(described_class::INTERVAL_SECONDS)
      expect(page.reload.resolve_set?).to be true
    end

    it "does not resolve a confirmed page on the tick after a stale seen_mismatched_ubids reset" do
      settle
      expect { nx.wait }.to nap(described_class::INTERVAL_SECONDS)
      tick2 = next_tick
      expect { tick2.wait }.to nap(described_class::INTERVAL_SECONDS)
      page = Page.from_tag_parts("PostgresBillingInvariant", "billing_mismatch")

      project.update(billable: false)
      tick3 = next_tick(tick2)
      expect { tick3.wait }.to nap(described_class::INTERVAL_SECONDS)
      expect(page.reload.resolve_set?).to be false

      project.update(billable: true)
      expect { next_tick(tick3).wait }.to nap(described_class::INTERVAL_SECONDS)
      expect(page.reload.resolve_set?).to be false
    end

    it "pages and naps without checking when the billing project does not exist" do
      expect(Clog).to receive(:emit).with(/missing or unbillable/, anything).and_call_original
      expect { nx.wait }.to nap(described_class::INTERVAL_SECONDS)
      expect(Page.from_tag_parts("PostgresBillingInvariant", "project")).not_to be_nil
    end

    # update_billing_records skips its whole rewrite when project.billable is
    # false, so treat that the same as a missing project rather than letting
    # every resource read as under billed.
    it "pages and naps without checking when the billing project is not billable" do
      settle
      project.update(billable: false)
      expect { nx.wait }.to nap(described_class::INTERVAL_SECONDS)
      expect(Page.from_tag_parts("PostgresBillingInvariant", "project")).not_to be_nil
      expect(Page.from_tag_parts("PostgresBillingInvariant", "billing_mismatch")).to be_nil
    end

    it "resolves the project page once the project is billable again" do
      Prog::PageNexus.assemble("stale", ["PostgresBillingInvariant", "project"], [], resource_id: nil)
      page = Page.from_tag_parts("PostgresBillingInvariant", "project")
      project
      expect { nx.wait }.to nap(described_class::INTERVAL_SECONDS)
      expect(page.reload.resolve_set?).to be true
    end

    it "resolves an existing page once the invariant holds again" do
      project
      Prog::PageNexus.assemble("stale", ["PostgresBillingInvariant", "billing_mismatch"], [], resource_id: nil)
      page = Page.from_tag_parts("PostgresBillingInvariant", "billing_mismatch")
      expect { nx.wait }.to nap(described_class::INTERVAL_SECONDS)
      expect(page.reload.resolve_set?).to be true
    end
  end

  describe "#billing_mismatches" do
    it "reports nothing when the billed set matches the expected set" do
      settle
      matching_records
      mismatches = nx.billing_mismatches
      expect(mismatches[:over]).to be_empty
      expect(mismatches[:under]).to be_empty
    end

    it "counts an active tagged record as billed" do
      matching_records
      expect(nx.billed_resource_ids).to eq Set[postgres_resource.id]
    end

    it "reports a settled resource billing nothing as under billed" do
      settle
      expect(nx.billing_mismatches[:under]).to eq [postgres_resource.ubid]
    end

    it "reports a record without chc_org_id as under billed, since CP cannot see it" do
      settle
      create_record(tags: Sequel.pg_jsonb({"slot" => "primary-vcpu"}))
      expect(nx.billed_resource_ids).to be_empty
      expect(nx.billing_mismatches[:under]).to eq [postgres_resource.ubid]
    end

    it "does not count a record whose span has already closed" do
      settle
      matching_records
      postgres_resource.active_billing_records_dataset
        .update(span: Sequel.lit("tstzrange(lower(span) - interval '1 hour', now() - interval '30 minutes')"))
      expect(nx.billed_resource_ids).to be_empty
      expect(nx.billing_mismatches[:under]).to eq [postgres_resource.ubid]
    end

    # upper(span) is also NULL for an empty range, so .active alone would count
    # this as billed even though CP's own .overlapping query sees nothing.
    it "does not count a record with an empty span" do
      settle
      matching_records
      postgres_resource.active_billing_records_dataset
        .update(span: Sequel.lit("tstzrange(now(), now())"))
      expect(nx.billed_resource_ids).to be_empty
      expect(nx.billing_mismatches[:under]).to eq [postgres_resource.ubid]
    end

    it "classifies a deactivated resource as over billed" do
      settle
      matching_records
      postgres_resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_org_id", "value" => "org-1"},
        {"key" => "chc_state", "value" => "deactivated"}]))
      expect(nx.billing_mismatches[:over]).to eq({postgres_resource.ubid => "deactivated"})
    end

    it "classifies a record with no resource row as over billed" do
      matching_records
      ubid = postgres_resource.ubid
      postgres_resource.destroy
      expect(nx.billing_mismatches[:over]).to eq({ubid => "no_resource_row"})
    end

    # The project is assumed Postgres-only; if a non-Postgres record still
    # carries the CP tag, classify it precisely rather than as no_resource_row.
    it "classifies a non-Postgres record in the project as over billed" do
      settle
      matching_records
      vm_id = Vm.generate_uuid
      BillingRecord.create(project_id: postgres_resource.project_id, resource_id: vm_id,
        resource_name: "some-vm", billing_rate_id: vcpu_rate_id, amount: 2,
        resource_tags: Sequel.pg_jsonb({"slot" => "primary-vcpu", "chc_org_id" => "org-1"}))
      expect(nx.billing_mismatches[:over]).to eq({UBID.to_ubid(vm_id) => "not_postgres"})
    end

    it "classifies a resource tearing down as over billed" do
      settle
      matching_records
      postgres_resource.incr_destroy
      expect(nx.billing_mismatches[:over]).to eq({postgres_resource.ubid => "destroying"})
    end

    # A normally running, CP-managed resource has no reason to be over billed,
    # so this is the fallback for a difference nothing else explains.
    it "classifies an otherwise-normal resource as unexplained" do
      settle
      expect(nx.over_billed_reason(postgres_resource.id)).to eq "unexplained"
    end
  end

  describe "#expected_resource_ids" do
    def settled? = nx.expected_resource_ids.include?(postgres_resource.id)

    it "includes a resource sitting at wait" do
      settle
      expect(settled?).to be true
    end

    # display_state calls these "running" too: cert/DNS refresh does not stop
    # billing, so a resource sitting there must not read as over billed.
    (PostgresResource::RUNNING_STRAND_LABELS - %w[wait]).each do |label|
      it "includes a resource at #{label}" do
        settle
        postgres_resource.strand.update(label:)
        expect(settled?).to be true
      end
    end

    # Provisioning reaches wait_representative_server before
    # update_billing_records, so records legitimately do not exist yet.
    it "excludes a resource still provisioning" do
      postgres_resource.strand.update(label: "wait_representative_server")
      expect(settled?).to be false
    end

    it "excludes a resource still in initial_provisioning even while at wait" do
      settle
      postgres_resource.incr_initial_provisioning
      expect(settled?).to be false
    end

    # billing_deactivate_suspend finalizes records, then wait_backup can sit
    # for hours with no tag and no destroy semaphore.
    it "excludes a resource in a billing_deactivate phase" do
      postgres_resource.strand.update(label: "billing_deactivate_wait_backup")
      expect(settled?).to be false
    end

    it "excludes a deactivated resource" do
      settle
      postgres_resource.update(tags: Sequel.pg_jsonb([{"key" => "chc_org_id", "value" => "org-1"},
        {"key" => "chc_state", "value" => "deactivated"}]))
      expect(settled?).to be false
    end

    # A resource with no chc_org_id tag was never CP-managed.
    it "excludes a resource that is not CP-managed" do
      postgres_resource.strand.update(label: "wait")
      expect(settled?).to be false
    end

    it "excludes a resource tearing down" do
      settle
      postgres_resource.incr_destroy
      expect(settled?).to be false
    end

    # A monitor reads whatever state the database is in, so a row whose strand
    # is gone must be skipped rather than raise.
    it "excludes a resource whose strand row is gone" do
      postgres_resource.strand.destroy
      expect(settled?).to be false
    end
  end
end
