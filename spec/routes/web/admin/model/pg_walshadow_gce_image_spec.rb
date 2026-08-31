# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe CloverAdmin, "PgWalshadowGceImage" do
  include AdminModelSpecHelper

  before do
    @instance = create_pg_walshadow_gce_image
    admin_account_setup_and_login
  end

  it "displays the PgWalshadowGceImage instance page correctly" do
    click_link "PgWalshadowGceImage"
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PgWalshadowGceImage"

    click_link @instance.admin_label
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PgWalshadowGceImage #{@instance.ubid}"
  end
end
