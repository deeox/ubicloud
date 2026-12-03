# frozen_string_literal: true

require_relative "../../spec_helper"

RSpec.describe Clover, "postgres branching" do
  let(:user) { create_account }
  let(:project) { project_with_default_policy(user) }
  let(:pg) do
    pg = create_postgres_resource(project:, location_id: Location::HETZNER_FSN1_ID)
    create_postgres_server(resource: pg)
    pg
  end

  def base
    "/project/#{project.ubid}/location/#{pg.display_location}/postgres/#{pg.name}/branching"
  end

  def audit_logs(action)
    DB[:audit_log].where(action:, ubid_type: "pg").select_map(:object_ids).map(&:to_a)
  end

  describe "unauthenticated" do
    it "cannot perform authenticated operations" do
      [:post, :get, :delete].each do |method|
        send method, base
        expect(last_response).to have_api_error(401, "must include personal access token in Authorization header")
      end
    end
  end

  describe "authenticated" do
    before do
      login_api
      project.set_ff_postgres_branching(true)
    end

    it "returns 404 when the feature flag is off" do
      project.set_ff_postgres_branching(false)
      [:get, :post].each do |method|
        send method, base
        expect(last_response).to have_api_error(404, "branching is not enabled for this project")
      end
    end

    it "returns 403 before the feature flag 404 without Postgres:view" do
      project.set_ff_postgres_branching(false)
      AccessControlEntry.dataset.destroy
      get base
      expect(last_response).to have_api_error(403)
    end

    it "enables branching" do
      get base
      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)).to eq({"enabled" => false})

      post base
      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)).to eq({"enabled" => true})
      expect(pg.reload.branching_enabled).to be true

      get base
      expect(last_response.status).to eq(200)
      expect(JSON.parse(last_response.body)).to eq({"enabled" => true})
      expect(audit_logs("enable_branching")).to eq([[pg.id]])
    end

    it "enables branching idempotently" do
      2.times do
        post base
        expect(last_response.status).to eq(200)
        expect(JSON.parse(last_response.body)).to eq({"enabled" => true})
      end
      expect(pg.reload.branching_enabled).to be true
      expect(audit_logs("enable_branching")).to eq([[pg.id]])
    end

    it "disables branching idempotently" do
      pg.update(branching_enabled: true)
      2.times do
        delete base
        expect(last_response.status).to eq(204)
      end
      expect(pg.reload.branching_enabled).to be false
      expect(audit_logs("disable_branching")).to eq([[pg.id]])
    end

    it "disables branching when the feature flag is off" do
      pg.update(branching_enabled: true)
      project.set_ff_postgres_branching(false)
      delete base
      expect(last_response.status).to eq(204)
      expect(pg.reload.branching_enabled).to be false
    end

    it "needs Postgres:view to show, Postgres:edit to enable and Postgres:delete to disable branching" do
      AccessControlEntry.dataset.destroy
      get base
      expect(last_response).to have_api_error(403)

      [user.id, @pat.id].each do
        AccessControlEntry.create(project_id: project.id, subject_id: it, action_id: ActionType::NAME_MAP["Postgres:view"])
      end

      get base
      expect(last_response.status).to eq(200)
      post base
      expect(last_response).to have_api_error(403)

      [user.id, @pat.id].each do
        AccessControlEntry.create(project_id: project.id, subject_id: it, action_id: ActionType::NAME_MAP["Postgres:edit"])
      end

      post base
      expect(last_response.status).to eq(200)
      delete base
      expect(last_response).to have_api_error(403)
      expect(pg.reload.branching_enabled).to be true

      [user.id, @pat.id].each do
        AccessControlEntry.create(project_id: project.id, subject_id: it, action_id: ActionType::NAME_MAP["Postgres:delete"])
      end

      delete base
      expect(last_response.status).to eq(204)
      expect(pg.reload.branching_enabled).to be false
    end
  end
end
