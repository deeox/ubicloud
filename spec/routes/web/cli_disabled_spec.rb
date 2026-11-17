# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe Clover, "web shell disabled" do
  let(:user) { create_account }

  let(:project) { user.projects.first }

  before do
    allow(Config).to receive(:enable_cli).and_return(false)
    login(user.email)
  end

  it "hides the Web Shell nav link" do
    expect(page).to have_no_link("Web Shell")
  end

  it "returns 404 for the Web Shell page" do
    visit "#{project.path}/cli"
    expect(page.status_code).to eq(404)
  end
end
