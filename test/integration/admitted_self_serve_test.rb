require "test_helper"

# Someone a listed install (ACCESS__EMAILS) lets in from its waitlist starts
# as open sign-up starts them: in a self-serve workspace of their own, whose
# Sprite sleeps when idle. Someone on the list itself, as on the installs
# Lanyard serves, keeps a workspace that is not (docs/deployments.md), as does
# someone let in by an invitation alone.
class AdmittedSelfServeTest < ActionDispatch::IntegrationTest
  teardown { OmniAuth.config.mock_auth[:ajent] = nil }

  test "an email let in from the waitlist starts self-serve, and its agent's Sprite sleeps when idle" do
    WaitlistEntry.create!(email: "let-in@example.net", admitted_at: Time.current)
    with_setting(:access, :emails, %w[ sam@example.com ]) do
      sign_in_via_ajent(subject: "sub-let-in", email: "let-in@example.net", ordinary: false)

      user = User.find_by!(oidc_sub: "sub-let-in") # tenancy-ok: the test reads the person it signed in
      assert_predicate user.personal_workspace, :self_serve?
      agent = user.made_agents.sole
      agent.create_computer!(provider: "sprites", state: "on")
      assert_equal true, agent.reload.conversation.definition[:computer][:idleStop]
    end
  end

  test "an email on the install's list keeps a workspace that is not self-serve, its Sprite never sleeping for idleness" do
    with_setting(:access, :emails, %w[ sam@example.com ]) do
      sign_in_via_ajent(subject: "sub-sam", email: "sam@example.com", ordinary: false)

      user = User.find_by!(oidc_sub: "sub-sam") # tenancy-ok: the test reads the person it signed in
      assert_not user.workspaces.exists?(self_serve: true)
      agent = user.made_agents.sole
      agent.create_computer!(provider: "sprites", state: "on")
      assert_not agent.reload.conversation.definition[:computer].key?(:idleStop)
    end
  end

  test "an email both listed and let in from the waitlist stays on the list's terms" do
    WaitlistEntry.create!(email: "sam@example.com", admitted_at: Time.current)
    with_setting(:access, :emails, %w[ sam@example.com ]) do
      sign_in_via_ajent(subject: "sub-sam", email: "sam@example.com", ordinary: false)

      assert_not User.find_by!(oidc_sub: "sub-sam").workspaces.exists?(self_serve: true) # tenancy-ok: the test reads the person it signed in
    end
  end

  test "an email let in only by an invitation to a shared workspace gets no self-serve workspace" do
    owner = User.create!(oidc_sub: "sub-owner", email: "owner@example.com")
    team = Workspace.create!(name: "Team")
    team.memberships.create!(user: owner, role: "owner")
    with_setting(:access, :emails, %w[ sam@example.com ]) do
      team.invite("guest@example.com", by: owner, admin: false).approve(by: owner)
      sign_in_via_ajent(subject: "sub-guest", email: "guest@example.com", ordinary: false)

      guest = User.find_by!(oidc_sub: "sub-guest") # tenancy-ok: the test reads the person it signed in
      assert_not guest.workspaces.exists?(personal: true, self_serve: true)
      assert_predicate guest, :only_invited?
    end
  end

  test "on open sign-up, an email an invitation lets in gets no self-serve workspace; anyone else does" do
    owner = User.create!(oidc_sub: "sub-owner", email: "owner@example.com")
    team = Workspace.create!(name: "Team")
    team.memberships.create!(user: owner, role: "owner")
    team.invite("guest@example.com", by: owner, admin: false)
    sign_in_via_ajent(subject: "sub-guest", email: "guest@example.com", ordinary: false)
    sign_in_via_ajent(subject: "sub-new", email: "new@example.net", ordinary: false)

    assert_not User.find_by!(oidc_sub: "sub-guest").workspaces.exists?(self_serve: true) # tenancy-ok: the test reads the person it signed in
    assert User.find_by!(oidc_sub: "sub-new").workspaces.exists?(personal: true, self_serve: true) # tenancy-ok: the test reads the person it signed in
  end
end
