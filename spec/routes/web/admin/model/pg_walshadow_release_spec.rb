# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe CloverAdmin, "PgWalshadowRelease" do
  include AdminModelSpecHelper

  before do
    @instance = create_pg_walshadow_release
    admin_account_setup_and_login
  end

  it "displays the PgWalshadowRelease instance page correctly" do
    click_link "PgWalshadowRelease"
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PgWalshadowRelease"

    click_link @instance.admin_label
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PgWalshadowRelease #{@instance.ubid}"
  end
end
