# frozen_string_literal: true

require_relative "../../../prog/postgres/spec_helper"
require_relative "../../../common/postgres_vpc_endpoint"

# The VPC endpoint teardown hooks of the override; kept apart from
# postgres_resource_nexus_spec.rb to leave that file to its other concerns.
RSpec.describe Prog::Postgres::PostgresResourceNexus::PrependMethods do # rubocop:disable RSpec/SpecFilePathFormat
  subject(:nx) { Prog::Postgres::PostgresResourceNexus.new(st) }

  let(:project) { Project.create(name: "test-project") }
  let(:postgres_resource) { create_aws_postgres_resource(project:) }
  let(:st) { postgres_resource.strand }
  let(:ve) { Prog::Postgres::PostgresVpcEndpointNexus.assemble(postgres_resource.id, service_name: "com.amazonaws.vpce.us-west-2.vpce-svc-0123456789abcdef0").subject }

  before do
    allow(Config).to receive(:postgres_service_project_id).and_return(Project.create(name: "postgres-service-project").id)
  end

  it "leaves the endpoints to wait_children_destroyed on destroy" do
    ve
    st.update(label: "destroy")
    expect { nx.destroy }.to hop("wait_children_destroyed")
    expect(Semaphore.where(strand_id: ve.id, name: "destroy").count).to eq 0
  end

  it "signals every endpoint still present once and holds until they are gone" do
    ve
    st.update(label: "wait_children_destroyed")
    expect { nx.wait_children_destroyed }.to nap(5)
    expect { nx.wait_children_destroyed }.to nap(5)
    expect(Semaphore.where(strand_id: ve.id, name: "destroy").count).to eq 1

    late = Prog::Postgres::PostgresVpcEndpointNexus.assemble(postgres_resource.id, service_name: "com.amazonaws.vpce.us-west-2.vpce-svc-0123456789abcdef1").subject
    expect { nx.wait_children_destroyed }.to nap(5)
    expect(Semaphore.where(strand_id: ve.id, name: "destroy").count).to eq 1
    expect(Semaphore.where(strand_id: late.id, name: "destroy").count).to eq 1

    # The endpoint's destroy label consumes the signal and marks itself destroying.
    ve.decr_destroy
    ve.incr_destroying
    expect { nx.wait_children_destroyed }.to nap(5)
    expect(Semaphore.where(strand_id: ve.id, name: "destroy").count).to eq 0
    expect(Semaphore.where(strand_id: late.id, name: "destroy").count).to eq 1
  end

  it "widens the destroy deadline to the endpoints' teardown budget once, without pushing it on later passes" do
    ve
    st.update(label: "destroy")
    expect { nx.destroy }.to hop("wait_children_destroyed")
    expect(Time.new(st.stack.first["deadline_at"])).to be_within(5).of(Time.now + 5 * 60)

    st.update(label: "wait_children_destroyed")
    expect { nx.wait_children_destroyed }.to nap(5)
    widened = Time.new(st.stack.first["deadline_at"])
    expect(widened).to be_within(5).of(Time.now + 20 * 60)

    expect { nx.wait_children_destroyed }.to nap(5)
    expect(Time.new(st.stack.first["deadline_at"])).to eq widened
    expect(st.stack.first["deadline_target"]).to be_nil
  end
end
