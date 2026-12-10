require "test_helper"

class Workspace::RolesTest < ActiveSupport::TestCase
  setup do
    @owner = User.sign_in!(sub: "sub-owner", email: "owner@example.com", name: "Owner")
    @workspace = Workspace.make(name: "Household", owner: @owner)
    @admin = @workspace.memberships.create!(user: User.sign_in!(sub: "sub-ada", email: "ada@example.com", name: "Ada"), role: "admin")
    @member = @workspace.memberships.create!(user: User.sign_in!(sub: "sub-bo", email: "bo@example.com", name: "Bo"), role: "member")
  end

  test "managers are the owner and admins; they invite, a member doesn't" do
    assert [ @workspace.owner_membership, @admin ].all?(&:manages?)
    assert_not @member.manages?
    assert @workspace.invites_from?(@admin.user)
    assert_not @workspace.invites_from?(@member.user)
  end

  test "managers remove members, only the owner removes an admin, nobody removes the owner, anyone leaves" do
    assert @member.removable_by?(@admin.user)
    assert @member.removable_by?(@owner)
    assert @admin.removable_by?(@owner)
    assert @admin.removable_by?(@admin.user)
    assert_not @admin.removable_by?(@member.user)
    assert_not @workspace.owner_membership.removable_by?(@admin.user)
    assert_not @workspace.owner_membership.removable_by?(@owner)
  end
end
