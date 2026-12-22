require "application_system_test_case"

# Turned away onto the waitlist (SessionsController::WAITLISTED), a person is still signed in at the provider:
# the page offers Check again, which lets them in once an admin has, and Sign out, for another account.
class WaitlistCheckAgainTest < ApplicationSystemTestCase
  teardown { OmniAuth.config.mock_auth[:ajent] = nil }

  [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
    test "at #{width}, a waitlisted person sees Check again and Sign out, and Check again lets them in once they are" do
      page.current_window.resize_to(width, height)
      with_setting(:access, :emails, %w[ sam@example.com ]) do
        sign_in_via_ajent(subject: "sub-waiting", email: "waiting@example.net", name: "Wren Example", ordinary: false)

        assert_current_path sign_in_path
        assert_selector "h1", text: "You’re on the waitlist."
        assert_text "We’ll email you when you’re in."
        assert_link "Sign out"
        click_on "Check again"
        assert_selector "h1", text: "You’re on the waitlist."

        WaitlistEntry.find_by!(email: "waiting@example.net").update!(admitted_at: Time.current) # tenancy-ok: the install's one list
        click_on "Check again"
        assert_no_selector "h1", text: "You’re on the waitlist."
        assert_no_current_path sign_in_path
      end
    ensure
      page.current_window.resize_to(1400, 1400)
    end
  end
end
