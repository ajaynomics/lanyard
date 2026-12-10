require "test_helper"

# The install lets anyone in, so a manager's invitation is approved as it is
# made, up to a day's allowance per inviter.
class Workspace::InviteWhenOpenTest < ActiveSupport::TestCase
  teardown { Rails.cache = @cache }

  setup do
    @cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    @owner = User.sign_in!(sub: "sub-owner", email: "owner@example.com", name: "Owner")
    @workspace = Workspace.make(name: "Household", owner: @owner)
    @admin = @workspace.memberships.create!(user: User.sign_in!(sub: "sub-ada", email: "ada@example.com", name: "Ada"), role: "admin").user
  end

  test "open, a manager's invitation is approved as it is made" do
    [ @owner, @admin ].each_with_index do |manager, i|
      invitation = @workspace.invite("newcomer#{i}@example.com", by: manager, admin: false)
      assert_not invitation.awaiting_approval?
      assert_equal manager, invitation.approver
    end
  end

  test "open, a person's invitations past the day's allowance wait for an admin, in any workspace, cancelled ones counted" do
    allowance = Workspace::OPEN_INVITATIONS_PER_PERSON_PER_DAY
    allowance.times { assert_not @workspace.invite("newcomer#{it}@example.com", by: @owner, admin: false).tap(&:destroy!).awaiting_approval? }

    assert @workspace.invite("one-more@example.com", by: @owner, admin: false).awaiting_approval?
    assert Workspace.make(name: "Other", owner: @owner).invite("elsewhere@example.com", by: @owner, admin: false).awaiting_approval?, "the same inviter in a second workspace still waits"
    assert_not @workspace.invite("by-another-manager@example.com", by: @admin, admin: false).awaiting_approval?, "another person has their own"
    assert_not @workspace.invite("by-an-admin@example.com", by: @owner, admin: true).awaiting_approval?, "an install admin's own is approved"

    travel 1.day + 1.second do
      assert_not @workspace.invite("tomorrow@example.com", by: @owner, admin: false).awaiting_approval?
    end
  end
end
