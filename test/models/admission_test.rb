require "test_helper"

class AdmissionTest < ActiveSupport::TestCase
  test "admits any verified email, and no blank one" do
    assert Admission.admits?("stranger@example.com")
    assert_not Admission.admits?("")
    assert_not Admission.admits?(nil)
  end

  test "with no email list, anyone verified is admitted and signs up openly" do
    with_setting(:access, :emails, []) do
      assert Admission.admits?("stranger@example.com")
      assert Admission.open_sign_up?
    end
  end

  test "with an email list, a new email not on it is refused" do
    with_setting(:access, :emails, %w[ sam@example.com ]) do
      assert_not Admission.admits?("stranger@example.com")
      assert_not Admission.admits?("sam@example.com.evil.test")
      assert_not Admission.admits?("")
      assert_not Admission.open_sign_up?
      assert_not Admission.self_serve?("sam@example.com")
    end
  end

  test "with an email list, a listed email and an approved invitee are admitted, and an existing account removed from the list is refused" do
    User.create!(oidc_sub: "sub-maya", email: "maya@example.com")
    owner = User.create!(oidc_sub: "sub-owner", email: "owner@example.com")
    workspace = Workspace.create!(name: "Team")
    workspace.memberships.create!(user: owner, role: "owner")

    with_setting(:access, :emails, %w[ sam@example.com ]) do
      assert Admission.admits?("Sam@Example.com")
      assert_not Admission.admits?("maya@example.com"), "taking someone off the list refuses them, account or not"

      invitation = workspace.invite("guest@example.com", by: owner, admin: false)
      assert invitation.awaiting_approval?, "with a list, an invitation waits for an install admin"
      assert_not Admission.admits?("guest@example.com")
      invitation.approve(by: owner)
      assert Admission.admits?("guest@example.com")
    end
  end

  test "with an email list, a waitlisted email let in is admitted until that is undone, and the list is unchanged" do
    entry = WaitlistEntry.add("waiting@example.net")
    with_setting(:access, :emails, %w[ sam@example.com ]) do
      assert_not Admission.admits?("waiting@example.net")
      entry.update!(admitted_at: Time.current)
      assert Admission.admits?("Waiting@Example.net")
      assert_not Admission.admits?("other@example.net")
      assert_equal %w[ sam@example.com ], Admission.emails
      entry.update!(admitted_at: nil)
      assert_not Admission.admits?("waiting@example.net")
    end
    entry.update!(admitted_at: Time.current)
    with_setting(:access, :owner, "operator@example.com") { assert_not Admission.admits?("waiting@example.net") }
  end

  test "an install that serves one person admits only them, so no stranger signs in as its owner" do
    with_setting(:access, :owner, "operator@example.com") do
      assert_not Admission.admits?("stranger@example.com")
      assert Admission.admits?("Operator@Example.com")
    end
  end

  test "an admin is on the admins list; nobody is one by default" do
    with_setting(:access, :admins, %w[ sam@example.com ]) do
      assert Admission.admin?("Sam@Example.com")
      assert_not Admission.admin?("maya@example.com")
      assert_not Admission.admin?(nil)
    end
    with_setting(:access, :admins, []) { assert_not Admission.admin?("sam@example.com") }
  end

  test "an email invited to a shared workspace, once an admin approves, or a member of one, is invited until it is removed from them all" do
    owner = User.create!(oidc_sub: "sub-owner", email: "owner@example.com")
    workspace = Workspace.create!(name: "Team")
    workspace.memberships.create!(user: owner, role: "owner")

    invitation = workspace.invitations.create!(email: "Guest@Example.com", inviter: owner)
    assert_not Admission.invited?("guest@example.com"), "not before an admin says yes"
    invitation.approve(by: owner)
    assert Admission.invited?("guest@example.com")
    assert Admission.invited?("GUEST@example.com")
    invitation.destroy!
    assert_not Admission.invited?("guest@example.com")

    guest = User.create!(oidc_sub: "sub-guest", email: "guest@example.com")
    membership = workspace.memberships.create!(user: guest, role: "member")
    assert Admission.invited?("guest@example.com")
    membership.destroy!
    assert_not Admission.invited?("guest@example.com")
  end

  test "a personal workspace invites nobody, nor does a workspace in an install that serves one person" do
    guest = User.create!(oidc_sub: "sub-guest", email: "guest@example.com")
    guest.personal_workspace
    assert_not Admission.invited?("guest@example.com"), "their personal workspace is not an invitation"

    workspace = Workspace.create!(name: "Team")
    workspace.memberships.create!(user: guest, role: "owner")
    with_setting(:access, :owner, "owner@example.com") { assert_not Admission.invited?("guest@example.com") }
  end

  # Who starts self-serve (User.create_signed_in), for four emails on each kind of install, none invited:
  # open sign-up starts everyone self-serve; a listed install only those let in from its waitlist and not on its list.
  {
    [ :open, "stranger@example.net" ] => true, [ :open, "listed@example.net" ] => true,
    [ :open, "let-in@example.net" ] => true, [ :open, "both@example.net" ] => true,
    [ :listed, "stranger@example.net" ] => false, [ :listed, "listed@example.net" ] => false,
    [ :listed, "let-in@example.net" ] => true, [ :listed, "both@example.net" ] => false
  }.each do |(install, email), self_serve|
    test "on #{install == :open ? "open sign-up" : "a listed install"}, #{email.split("@").first} #{self_serve ? "starts" : "does not start"} self-serve" do
      WaitlistEntry.create!(email: "let-in@example.net", admitted_at: Time.current)
      WaitlistEntry.create!(email: "both@example.net", admitted_at: Time.current)
      with_setting(:access, :emails, install == :open ? [] : %w[ listed@example.net both@example.net ]) do
        assert_equal install == :open, Admission.open_sign_up?
        assert_not Admission.invited?(email)
        assert_equal self_serve, Admission.self_serve?(email)
      end
    end
  end
end
