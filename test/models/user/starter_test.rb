require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# Who starts with the install's starter agent (User#start_starter): everyone the
# install itself lets in, each their own; not someone who came in only through
# an invitation to a shared workspace, who uses its agents.
class User::StarterTest < ActiveSupport::TestCase
  include AgentTestHelper

  test "each person on the install's list gets their own starter, the second at the next free address" do
    first = User.sign_in!(sub: "sub-first", email: "first@example.com", name: "First")
    second = User.sign_in!(sub: "sub-second", email: "second@example.com", name: "Second")

    assert_equal 1, first.agents.count
    assert_equal 1, second.agents.count, "the second person on the list starts with an agent too"
    assert_equal first.agents.sole.name, second.agents.sole.name
    assert_not_equal first.agents.sole.email_name, second.agents.sole.email_name
    assert_equal second.personal_workspace, second.agents.sole.workspace
  end

  test "someone who came in only through a workspace invitation gets none, and uses its agents" do
    owner = User.sign_in!(sub: "sub-owner", email: "owner@example.com", name: "Owner")
    team = Workspace.make(name: "Team", owner: owner)
    team.invitations.create!(email: "guest@example.com", inviter: owner).approve(by: owner)

    guest = User.sign_in!(sub: "sub-guest", email: "guest@example.com", name: "Guest")
    assert_empty guest.agents
    assert_equal 1, owner.agents.count
  end

  test "with an email list, a listed person also invited to a shared workspace still gets their own starter" do
    owner = User.sign_in!(sub: "sub-owner", email: "owner@example.com", name: "Owner")
    team = Workspace.make(name: "Team", owner: owner)
    team.invitations.create!(email: "sam@example.com", inviter: owner).approve(by: owner)

    with_setting(:access, :emails, %w[ sam@example.com ]) do
      sam = User.sign_in!(sub: "sub-sam", email: "Sam@Example.com", name: "Sam")
      assert_equal 1, sam.agents.count, "on the list, so the install let them in, not only the invitation"
      assert_equal sam.personal_workspace, sam.agents.sole.workspace
    end
  end

  test "with an email list, someone let in from the waitlist and also invited still gets their own starter" do
    owner = User.sign_in!(sub: "sub-owner", email: "owner@example.com", name: "Owner")
    team = Workspace.make(name: "Team", owner: owner)
    team.invitations.create!(email: "wai@example.com", inviter: owner).approve(by: owner)
    WaitlistEntry.create!(email: "wai@example.com", admitted_at: Time.current)

    with_setting(:access, :emails, %w[ sam@example.com ]) do
      wai = User.sign_in!(sub: "sub-wai", email: "wai@example.com", name: "Wai")
      assert_equal 1, wai.agents.count, "let in from the waitlist, so the install let them in, not only the invitation"
    end
  end
end
