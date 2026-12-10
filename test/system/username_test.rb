require "application_system_test_case"

# The username step as a browser meets it: the field checks what is typed, and a suggestion is one tap.
class UsernameTest < ApplicationSystemTestCase
  test "typing a taken username says so, and tapping a suggestion takes it" do
    User.create!(oidc_sub: "other", email: "maya@elsewhere.test", username: "maya") # tenancy-ok: another person, for the test
    sign_in_via_ajent(name: "Maya Okafor")
    assert_field "Your username", with: "mayaokafor"
    assert_text "✓ Yours"

    fill_in "Your username", with: "maya"
    assert_text "@maya is taken"

    click_link "@mayao"
    assert_field "Your username", with: "mayao"
    assert_text "✓ Yours"
    click_button "Claim @mayao"

    assert_selector ".home-card"
    assert_equal "mayao", User.find_by!(oidc_sub: "42").username # tenancy-ok: test reads the person it signed in
  end

  test "the browser's time zone goes with the first username, so the agent reads a time as the person's" do
    page.driver.browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: "America/Toronto")
    sign_in_via_ajent(name: "Maya Okafor")
    click_button "Claim @mayaokafor"

    assert_selector ".home-card"
    assert_equal "Eastern Time (US & Canada)", User.find_by!(oidc_sub: "42").agents.sole.time_zone # tenancy-ok: test reads the person it signed in
  ensure
    page.driver.browser.execute_cdp("Emulation.setTimezoneOverride", timezoneId: "")
  end
end
