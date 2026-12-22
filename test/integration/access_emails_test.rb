require "test_helper"

# An install that lists who may sign up (ACCESS__EMAILS) turns away anyone
# new who is not on it, and tells them on the sign-in page they are on its
# waitlist (WaitlistTest).
class AccessEmailsTest < ActionDispatch::IntegrationTest
  teardown { OmniAuth.config.mock_auth[:ajent] = nil }

  test "a new email not on the list is refused at sign-in, and nobody is made for it" do
    with_setting(:access, :emails, %w[ sam@example.com ]) do
      sign_in_via_ajent(subject: "sub-stranger", email: "stranger@example.net", ordinary: false)

      assert_equal sign_in_path, path
      assert_equal "You’re on the waitlist. We’ll email you when you’re in.", flash[:alert]
      assert_includes response.body, "You’re on the waitlist. We’ll email you when you’re in."
      assert_nil User.find_by(oidc_sub: "sub-stranger") # tenancy-ok: test checks nobody was made
    end
  end

  test "a listed email signs in" do
    with_setting(:access, :emails, %w[ sam@example.com ]) do
      sign_in_via_ajent(subject: "sub-sam", email: "sam@example.com", ordinary: false)

      assert_not_equal sign_in_path, path
      assert User.find_by(oidc_sub: "sub-sam") # tenancy-ok: test reads the person it signed in
    end
  end

  test "someone taken off the list is refused at their next request, though they have an account" do
    with_setting(:access, :emails, %w[ sam@example.com maya@example.com ]) do
      sign_in_via_ajent(subject: "sub-maya", email: "maya@example.com")
      assert_not_equal sign_in_path, path
    end

    with_setting(:access, :emails, %w[ sam@example.com ]) do
      get root_path
      assert_redirected_to sign_in_path
    end
  end
end
