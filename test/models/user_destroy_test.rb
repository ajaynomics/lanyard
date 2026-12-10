require "test_helper"

# A person whose agents are gone can be deleted: their username, email and sign-in (oidc_sub) are free for a new
# account. Their workspaces stay, with what is in them; deleting a workspace is its own step (Workspace::Deletable).
class UserDestroyTest < ActiveSupport::TestCase
  test "a person whose only workspace is empty is deleted, the workspace stays, and their username, email and sign-in are free again" do
    person = User.create!(oidc_sub: "wren-sub", email: "wren@example.com", username: "wren")
    workspace = person.personal_workspace
    person.start_agent("Robin").destroy!

    person.destroy!

    assert_not User.exists?(person.id)
    assert Workspace.exists?(workspace.id)
    assert_not Workspace::Membership.exists?(user_id: person.id)
    assert User.create!(oidc_sub: "wren-sub", email: "wren@example.com", username: "wren")
  end

  test "a workspace whose only member is deleted keeps what is set up in it" do
    person = User.create!(oidc_sub: "wren-sub", email: "wren@example.com", username: "wren")
    workspace = person.personal_workspace
    room = workspace.campfire_rooms.create!(room_id: 99)

    person.destroy!

    assert Workspace.exists?(workspace.id)
    assert Workspace::CampfireRoom.exists?(room.id)
  end

  test "a workspace another person is in stays when one of its members is deleted" do
    person = User.create!(oidc_sub: "wren-sub", email: "wren@example.com", username: "wren")
    other = User.create!(oidc_sub: "jo-sub", email: "jo@example.com", username: "jo")
    shared = Workspace.create!(name: "Shared")
    shared.memberships.create!(user: other, role: "owner")
    shared.memberships.create!(user: person, role: "member")

    person.destroy!

    assert Workspace.exists?(shared.id)
    assert_equal [ other ], shared.reload.members
  end
end
