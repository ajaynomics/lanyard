require "test_helper"

# ACCESS__OWNER_EMAIL: an install that serves one person, the only one it lets
# in (Admission). Unset, each person has their own.
class InstallOwnerTest < ActionDispatch::IntegrationTest
  OWNER = "operator@example.com".freeze

  teardown { OmniAuth.config.mock_auth[:ajent] = nil }

  def sign_in(subject, email, name)
    reset!
    sign_in_via_ajent(subject:, email:, name:)
    claim_username if path == edit_username_path
  end

  test "without an owner, each person has their own" do
    sign_in "sub-maya", OWNER, "Maya"
    sign_in "sub-robin", "member@example.com", "Robin"
    assert_equal 2, User.count # tenancy-ok: counts every person
  end
end
