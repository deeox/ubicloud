# frozen_string_literal: true

require_relative "spec_helper"

RSpec.describe CloverAdmin, "PgWalshadowAwsAmi" do
  include AdminModelSpecHelper

  before do
    @instance = create_pg_walshadow_aws_ami
    admin_account_setup_and_login
  end

  it "displays the PgWalshadowAwsAmi instance page correctly" do
    click_link "PgWalshadowAwsAmi"
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PgWalshadowAwsAmi"

    click_link @instance.admin_label
    expect(page.status_code).to eq 200
    expect(page.title).to eq "Ubicloud Admin - PgWalshadowAwsAmi #{@instance.ubid}"
  end
end
