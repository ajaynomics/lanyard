require "application_system_test_case"

# A newcomer's "Hire yours" on the sign-in page goes through the provider, not back to
# the sign-in page (it once linked to the card, which looped): signed in, she
# lands on the card. The provider is OmniAuth's test mode here.
class HireYoursTest < ApplicationSystemTestCase
  teardown { OmniAuth.config.mock_auth[:ajent] = nil }

  test "Hire yours on the sign-in page signs a newcomer in through the provider" do
    with_setting(:app, :sign_up_card, true) do
      visit "/sign_in"
      mock_ajent_auth
      click_button "Hire yours →"

      assert_no_current_path "/sign_in"
      assert_selector "h1", exact_text: "Shortest hiring process you’ll ever run."
    end
  end
end
