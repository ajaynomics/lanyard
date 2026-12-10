require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Signing out ends the session for good. The session cookie held who was
# signed in and lasts 30 days from the last visit (expire_after), so every
# response that read the session wrote the cookie again: one sent before
# sign-out and answered after it put the old cookie back, and the old cookie
# itself still signed the person in. Who is signed in is a Session record
# now, ended at sign-out; a cookie that names an ended one signs nobody in.
class SignOutSticksTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  test "after signing out, the session cookie from before signs nobody in" do
    sign_in_via_ajent
    before = saved_cookies

    delete sign_out_path
    restore before
    get settings_account_path

    assert_redirected_to sign_in_path
  end

  test "a request sent before sign-out and answered after it can't sign the browser back in" do
    sign_in_via_ajent
    before = saved_cookies

    delete sign_out_path
    # Sent with the cookies from before sign-out; whatever its answer sets is kept.
    restore before
    get pwa_service_worker_path
    get settings_account_path

    assert_redirected_to sign_in_path
  end

  test "signing out on one device leaves the person's other devices signed in" do
    phone, laptop = open_session, open_session
    [ phone, laptop ].each { sign_in_on(it) }

    phone.delete sign_out_path
    phone.get settings_account_path
    phone.assert_redirected_to sign_in_path
    laptop.get settings_account_path
    laptop.assert_response :success
  end

  test "signing in again starts a new session: the cookie from the sign-in before signs nobody in" do
    sign_in_via_ajent
    before = saved_cookies

    sign_in_via_ajent
    get settings_account_path
    assert_response :success, "the new sign-in is signed in"
    restore before
    get settings_account_path

    assert_redirected_to sign_in_path
  end

  test "a session cookie someone left in the browser before sign-in is not the one signed in" do
    get sign_in_path
    planted = saved_cookies

    sign_in_via_ajent
    restore planted
    get settings_account_path

    assert_redirected_to sign_in_path
  end

  test "a session lasts 30 days from its last visit, and not a day more" do
    sign_in_via_ajent

    travel 29.days
    get settings_account_path
    assert_response :success
    travel 29.days
    get settings_account_path
    assert_response :success, "each visit starts its 30 days again"
    travel 31.days
    get settings_account_path

    assert_redirected_to sign_in_path
  end

  test "leaving the last workspace that lets a person in ends their session, and the cookie from before signs nobody in" do
    owner = create_user(name: "Owner")
    workspace = Workspace.make(name: "Household", owner: owner)
    bo = User.create!(oidc_sub: "sub-bo", email: "bo@example.com")
    membership = workspace.memberships.create!(user: bo, role: "member")
    with_setting(:access, :emails, [ owner.email ]) do
      sign_in_via_ajent(subject: "sub-bo", email: "bo@example.com", name: "Bo")
      claim_username("bo")
      get settings_account_path
      assert_response :success
      before = saved_cookies

      delete workspace_membership_path(workspace, membership)
      assert_redirected_to sign_in_path
      restore before
      Workspace::Membership.create!(workspace: workspace, user: membership.user, role: "member")
      get settings_account_path

      assert_redirected_to sign_in_path
    end
  end

  test "sign-in keeps where the person was going, and sign-out clears it with the rest" do
    get settings_account_path
    assert_redirected_to sign_in_path
    assert_equal settings_account_path, session[:return_to]

    sign_in_via_ajent
    claim_username
    assert_equal settings_account_path, path, "back where they were going"
    assert session[:workspace_id]

    delete sign_out_path
    assert_nil session[:workspace_id]
    assert_nil session[:return_to]
  end

  private
    def saved_cookies = cookies.to_hash

    # The browser's cookies as they were: any it has now that it didn't have then are dropped.
    def restore(saved)
      (cookies.to_hash.keys - saved.keys).each { cookies.delete(it) }
      saved.each { |name, value| cookies[name] = value }
    end

    def sign_in_on(device)
      mock_ajent_auth
      User.find_or_create_by!(oidc_sub: OmniAuth.config.mock_auth[:ajent].uid) { it.email = OmniAuth.config.mock_auth[:ajent].info.email } # tenancy-ok: the test's own person
      device.get "/auth/ajent/callback"
      device.follow_redirect! while device.response.redirect?
      device.get settings_account_path
      device.assert_response :success
    end
end
