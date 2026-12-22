require "test_helper"
require "rake"

# A test sign-up purged (users:purge) can sign up again from scratch: the same
# sign-in at the provider makes a fresh person with a fresh personal workspace.
class PurgeAndSignUpAgainTest < ActionDispatch::IntegrationTest
  setup { Rails.application.load_tasks unless Rake::Task.task_defined?("users:purge") }
  teardown { OmniAuth.config.mock_auth[:ajent] = nil }

  test "sign up, purge, sign up again: a fresh person and personal workspace for the same sign-in" do
    with_setting(:app, :sign_up_card, true) do
      sign_in_via_ajent(subject: "sub-tester", email: "tester@example.test", name: "Test Person", email_verified: true, ordinary: false)
      first = User.find_by!(oidc_sub: "sub-tester") # tenancy-ok: the person this test signed up
      workspace, agent = first.personal_workspace, first.starter
      assert agent

      ENV["EMAIL"] = "tester@example.test"
      capture_io { Rake::Task["users:purge"].execute }
      ENV.delete("EMAIL")
      reset!

      sign_in_via_ajent(subject: "sub-tester", email: "tester@example.test", name: "Test Person", email_verified: true, ordinary: false)
      again = User.find_by!(oidc_sub: "sub-tester") # tenancy-ok: the person this test signed up again
      assert_not_equal first.id, again.id
      assert again.personal_workspace
      assert_not_equal workspace.id, again.personal_workspace.id
      assert again.starter
      assert_equal edit_sign_up_path, path, "the sign-up card, as a new person"
    end
  ensure
    ENV.delete("EMAIL")
  end
end
