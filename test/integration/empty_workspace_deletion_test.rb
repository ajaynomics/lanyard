require "test_helper"
require "timeout"
require_relative "../test_helpers/workspace_deletion_test_helper"

class EmptyWorkspaceDeletionTest < ActionDispatch::IntegrationTest
  setup do
    sign_in_via_ajent
    @owner = User.find_by!(oidc_sub: "42") # tenancy-ok: the synthetic person signed in above
    @target = Workspace.make(name: "Spare room", owner: @owner)
    @neighbor = Workspace.make(name: @target.name, owner: @owner)
  end

  test "the owner explicitly deletes only the named empty workspace and its membership" do
    membership = @target.memberships.sole
    neighbor_membership = @neighbor.memberships.sole
    personal_workspace = @owner.personal_workspace

    token = confirmation_for(@target)
    assert_difference -> { Workspace.count }, -1 do
      assert_difference -> { Workspace::Membership.count }, -1 do
        delete workspace_path(@target), params: { confirm_name: @target.name, confirmation: token }
      end
    end
    assert_redirected_to workspaces_path
    refute Workspace.exists?(@target.id)
    refute Workspace::Membership.exists?(membership.id)
    assert_equal neighbor_membership, @neighbor.reload.memberships.sole
    assert_equal personal_workspace, @owner.reload.personal_workspace
    follow_redirect!
    assert_equal personal_workspace.id, session[:workspace_id]
    assert_select "[role=status]", text: /Deleted Spare room/
  end

  test "the typed name and current confirmation for this exact workspace are both required" do
    token = confirmation_for(@target)
    refuse @target, confirm_name: "Spare", confirmation: token
    refuse @target, confirm_name: @target.name
    refuse @target, confirm_name: @target.name, confirmation: "broken"
    refuse @neighbor, confirm_name: @neighbor.name, confirmation: token

    travel 1.second do
      @target.update!(name: "Renamed room")
      refuse @target, confirm_name: @target.name, confirmation: token
    end
  end

  test "the confirmation expires" do
    token = confirmation_for(@target)
    travel 16.minutes do
      refuse @target, confirm_name: @target.name, confirmation: token
    end
  end

  test "adding an invitation after confirmation prevents deletion" do
    token = confirmation_for(@target)
    invitation = @target.invitations.create!(email: "guest@example.com", inviter: @owner)
    refuse @target, confirm_name: @target.name, confirmation: token
    assert invitation.reload.persisted?
    get workspace_path(@target)
    assert_select "#delete_workspace", count: 0
  end

  test "personal workspaces and another owner's workspaces cannot be deleted" do
    personal = @owner.personal_workspace
    token = confirmation_for(@target)
    get workspace_path(personal)
    assert_select "#delete_workspace", count: 0
    refuse personal, confirm_name: personal.name, confirmation: token

    other_owner = User.create!(oidc_sub: "other-owner", email: "member@example.com", name: "Other Owner")
    foreign = Workspace.make(name: @target.name, owner: other_owner)
    assert_no_difference [ -> { Workspace.count }, -> { Workspace::Membership.count } ] do
      delete workspace_path(foreign), params: { confirm_name: foreign.name, confirmation: token }
    end
    assert_response :not_found
  end

  test "a former owner who still belongs cannot use their confirmation" do
    token = confirmation_for(@target)
    other_owner = User.create!(oidc_sub: "other-owner", email: "member@example.com", name: "Other Owner")
    new_owner = @target.memberships.create!(user: other_owner, role: "member")
    new_owner.take_ownership

    get workspace_path(@target)
    assert_select "#delete_workspace", count: 0
    assert_no_difference [ -> { Workspace.count }, -> { Workspace::Membership.count } ] do
      delete workspace_path(@target), params: { confirm_name: @target.name, confirmation: token }
    end
    assert_response :not_found
    assert_equal other_owner, @target.reload.owner
  end

  private
    def confirmation_for(workspace)
      get workspace_path(workspace)
      assert_response :success
      assert_select "#delete_workspace input[name=confirmation]" do |inputs|
        return inputs.sole["value"]
      end
    end

    def refuse(workspace, **params)
      assert_no_difference [ -> { Workspace.count }, -> { Workspace::Membership.count } ] do
        delete workspace_path(workspace), params: params
      end
      assert_redirected_to workspace_path(workspace)
    end
end

class EmptyWorkspaceDeletionTransactionTest < ActionDispatch::IntegrationTest
  include WorkspaceDeletionTestHelper

  self.use_transactional_tests = false

  test "a refused delete rolls back in a real request and can be retried" do
    owner = User.create!(oidc_sub: "empty-workspace-transaction", email: "operator@example.com", name: "Synthetic Owner", username: "owner")
    personal = owner.personal_workspace
    personal.agents.create!(user: owner, name: "Synthetic existing agent", instructions: "Help.", model: Agent.models.first)
    workspace = Workspace.make(name: "Synthetic rollback", owner: owner)
    membership = workspace.memberships.sole
    path = workspace_path(workspace)
    get path
    sign_in_via_ajent(subject: owner.oidc_sub)
    assert_response :success
    token = css_select("#delete_workspace input[name=confirmation]").sole["value"]
    fields = { confirm_name: workspace.name, confirmation: token }

    refuse_workspace_delete(workspace) do
      error = assert_raises(ActiveRecord::StatementInvalid) { delete path, params: fields }
      assert_match "synthetic refusal", error.message
      assert_equal membership, workspace.reload.memberships.sole
    end

    delete path, params: fields
    assert_redirected_to workspaces_path
    refute Workspace.exists?(workspace.id)
    refute Workspace::Membership.exists?(membership.id)
  ensure
    owner&.destroy!
    Workspace.find_by(id: personal.id)&.destroy! if personal
    Workspace.find_by(id: workspace.id)&.destroy! if workspace
  end

  test "a contact save already in progress wins against an older delete confirmation" do
    owner = User.create!(oidc_sub: "empty-workspace-contact-race", email: "operator@example.com", name: "Synthetic Owner")
    personal = owner.personal_workspace
    personal.agents.create!(user: owner, name: "Synthetic existing agent", instructions: "Help.", model: Agent.models.first)
    workspace = Workspace.make(name: "Synthetic contact race", owner: owner)
    membership = workspace.memberships.sole
    path = workspace_path(workspace)
    deleter = open_session { |browser| browser.sign_in_via_ajent(subject: owner.oidc_sub) }
    deleter.get path
    token = deleter.css_select("#delete_workspace input[name=confirmation]").sole["value"]

    postgresql = Workspace.connection_db_config.adapter == "postgresql"
    Workspace.with_connection do |writer|
      ready = Queue.new
      thread = nil

      writer.transaction do
        # The same membership save as the contact settings action, held open
        # so the delete request starts before the update can commit.
        assert membership.update(sole_contact: nil, phone_number: "2025550100")

        if postgresql
          thread = Thread.new do
            Workspace.with_connection do |db|
              ready << db.select_value("SELECT pg_backend_pid()")
              deleter.delete path, params: { confirm_name: workspace.name, confirmation: token }
            end
          end
          # Release the save only once the delete path waits on the actual writer.
          # Before the fix it waits at DELETE, after all of its checks ran.
          pid = writer.select_value("SELECT pg_backend_pid()")
          reader_pid = ready.pop(timeout: 5)
          assert reader_pid, "the delete request must lease its own connection"
          refute_equal pid, reader_pid
          Workspace.uncached do
            Timeout.timeout(5) do
              Thread.pass until writer.select_value("SELECT #{pid} = ANY(pg_blocking_pids(#{reader_pid}))")
            end
          end
        else
          # SQLite holds a database-wide write lock for the open transaction, so
          # the delete request starts concurrently and waits on BEGIN IMMEDIATE
          # until this save commits.
          writer_thread = Thread.current
          signaled = false
          callback = ->(*, payload) do
            next if signaled || Thread.current == writer_thread
            next unless payload[:sql].to_s.include?("workspaces")
            signaled = true
            ready << true
          end
          ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
            thread = Thread.new do
              deleter.delete path, params: { confirm_name: workspace.name, confirmation: token }
            end
            assert ready.pop(timeout: 5), "the delete request should start while the contact save is open"
          end
        end
      end

      assert thread.join(5), "the delete request should finish after the contact commit"
      deleter.assert_redirected_to path
      assert_equal "2025550100", workspace.reload.memberships.find(membership.id).phone_number
    ensure
      thread&.join(2) || thread&.kill&.join
      owner&.destroy!
      personal&.reload&.destroy!
      Workspace.find_by(id: workspace.id)&.destroy! if workspace
    end
  end
end
