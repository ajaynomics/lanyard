require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# A shared workspace has one owner, admins and members. Its managers (owner and
# admins) invite and remove members; only the owner removes an admin, makes
# someone an admin or a member, hands the workspace on or deletes it. Nobody
# removes the owner, and anyone may leave.
class WorkspaceRolesTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    install_sidecar_settings
    @owner = create_user(name: "Owner")
    @workspace = Workspace.make(name: "Household", owner: @owner)
    @admin = @workspace.memberships.create!(user: create_user(name: "Ada"), role: "admin")
    @member = @workspace.memberships.create!(user: create_user(name: "Bo"), role: "member")
    @other_admin = @workspace.memberships.create!(user: create_user(name: "Cy"), role: "admin")
  end
  teardown { remove_sidecar_settings }

  test "an admin invites, and cancels an invitation" do
    sign_in_as "Ada"
    post workspace_invitations_path(@workspace), params: { invitation: { email: "newcomer@example.com" } }
    assert_redirected_to workspace_path(@workspace)
    invitation = @workspace.invitations.find_by!(email: "newcomer@example.com")

    get workspace_path(@workspace)
    assert_select "#invitations_title"
    delete workspace_invitation_path(@workspace, invitation)
    assert_redirected_to workspace_path(@workspace)
    assert_not @workspace.invitations.exists?(invitation.id)
  end

  test "an admin removes a member, but not an admin or the owner, and cannot change roles or ownership" do
    sign_in_as "Ada"
    get workspace_path(@workspace)
    assert_select "##{dom_id(@member)} button", text: "Remove"
    assert_select "##{dom_id(@other_admin)} button", count: 0
    assert_select "button", text: /Make (admin|member|owner)/, count: 0

    delete workspace_membership_path(@workspace, @other_admin)
    assert_response :forbidden
    delete workspace_membership_path(@workspace, @workspace.owner_membership)
    assert_response :forbidden
    patch workspace_membership_path(@workspace, @member), params: { role: "admin" }
    assert_response :not_found
    post workspace_membership_ownership_path(@workspace, @admin)
    assert_response :not_found

    delete workspace_membership_path(@workspace, @member)
    assert_redirected_to workspace_path(@workspace)
    assert_equal %w[ admin admin owner ], @workspace.memberships.order(:role).pluck(:role)
  end

  test "a member can't invite" do
    sign_in_as "Bo"
    post workspace_invitations_path(@workspace), params: { invitation: { email: "newcomer@example.com" } }
    assert_response :not_found
    assert_empty @workspace.invitations
  end

  test "the owner makes a member an admin and back, removes an admin, and never makes a second owner" do
    sign_in_as "Owner"
    get workspace_path(@workspace)
    assert_select "##{dom_id(@member)} button", text: "Make admin"
    assert_select "##{dom_id(@admin)} button", text: "Make member"

    patch workspace_membership_path(@workspace, @member), params: { role: "admin" }
    assert_redirected_to workspace_path(@workspace)
    assert @member.reload.admin?
    patch workspace_membership_path(@workspace, @member), params: { role: "member" }
    assert @member.reload.member?

    patch workspace_membership_path(@workspace, @member), params: { role: "owner" }
    assert_response :unprocessable_entity
    patch workspace_membership_path(@workspace, @workspace.owner_membership), params: { role: "member" }
    assert_response :not_found
    assert_equal @owner, @workspace.reload.owner

    delete workspace_membership_path(@workspace, @admin)
    assert_redirected_to workspace_path(@workspace)
    assert_not @workspace.member?(@admin.user)
  end

  test "an admin may leave" do
    sign_in_as "Ada"
    delete workspace_membership_path(@workspace, @admin)
    assert_response :redirect
    assert_not @workspace.member?(@admin.user)
  end

  private
    def sign_in_as(name)
      sign_in_via_ajent(subject: "sub-#{name.downcase}", email: "#{name.downcase}@example.com", name: name)
    end
end
