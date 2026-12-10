require "test_helper"
require_relative "../../test_helpers/workspace_deletion_test_helper"

class Workspace::DeletableTest < ActiveSupport::TestCase
  include WorkspaceDeletionTestHelper

  setup do
    @owner = User.create!(oidc_sub: "empty-workspace-owner", email: "operator@example.com")
    @workspace = Workspace.make(name: "Unused", owner: @owner)
    @neighbor = Workspace.make(name: "Keep", owner: @owner)
    @membership = @workspace.memberships.sole
    @confirmation = @workspace.deletion_confirmation(by: @owner, verified_email: @owner.email)
    assert @confirmation
    assert_predicate @workspace, :deletable?
  end

  test "an agent and its archived conversation still count" do
    agent = agent_in(@workspace)
    conversation = agent.conversation
    conversation.archive
    assert_refused(agent, conversation)
  end

  test "a second member counts, even after the owner loaded memberships" do
    @workspace.memberships.load
    member = User.create!(oidc_sub: "empty-workspace-member", email: "member@example.com")
    assert_refused @workspace.memberships.create!(user: member, role: "member")
  end

  test "a connector counts" do
    assert_refused @workspace.mcp_servers.create!(user: @owner, name: "docs", url: "https://docs.example.com/mcp")
  end

  test "an install connector still counts after the install removes its configuration" do
    Workspace::InstallConnector.insert!({ workspace_id: @workspace.id, name: "retired", api_key: "synthetic" })
    assert_refused @workspace.install_connectors.sole
  end

  test "a mail domain counts without using its vault entry" do
    assert_refused @workspace.create_mail_domain!(domain: "work.example.com", smtp_host: "smtp.example.com", vault_entry: "Synthetic mail")
  end

  test "a prior import counts" do
    assert_refused @workspace.create_import!(source_digest: "synthetic", source_version: "20261115040000")
  end

  test "setup history counts after the manager stopped existing" do
    # A setup can retain its manager id after the agent is gone.
    Workspace::AgentSetup.insert!({ workspace_id: @workspace.id, manager_id: -1, manager_name: "Former manager",
      request_id: SecureRandom.uuid, approved_by_id: @owner.id, operator_id: @owner.id, name: "Setup",
      instructions: "Help.", authorization: "Synthetic approval", revoked_at: Time.current })
    assert_refused @workspace.agent_setups.sole
  end

  test "a Campfire room counts" do
    assert_refused @workspace.campfire_rooms.create!(room_id: 123)
  end

  test "a contact route counts even with an inconsistent agent from another workspace" do
    agent = agent_in(@neighbor)
    Workspace::ContactRoute.insert!({ workspace_id: @workspace.id, agent_id: agent.id, contact: "synthetic@example.com" })
    assert_refused @workspace.contact_routes.sole, agent
  end

  test "a pending instruction proposal counts" do
    assert_refused @workspace.proposals.create!(proposed_by: @owner, instructions: "Help.")
  end

  test "cleared instructions still have retained revisions" do
    @workspace.change_instructions("Help.", by: @owner)
    @workspace.change_instructions("", by: @owner)
    assert_refused(*@workspace.revisions)
  end

  test "a neighbor's instruction revision retains its workspace provenance" do
    agent = agent_in(@neighbor)
    revision = agent.revisions.create!(model: agent.model, instructions: "Help.", instruction_workspace: @workspace)
    assert_refused revision
  end

  test "approval history alone does not stop the ordinary empty workspace deletion" do
    assert Workspace::ApprovalChange.save_workspace_policy(@workspace, { approval_policy: "others" }, by: @owner, email: @owner.email)
    assert Workspace::ApprovalChange.save_workspace_policy(@workspace, { approval_policy: "" }, by: @owner, email: @owner.email)
    assert_nil @workspace.reload.approval_policy
    assert_equal 2, @workspace.approval_changes.count
    assert_predicate @workspace, :deletable?, "approval history alone should not make a workspace non-empty"

    @confirmation = @workspace.deletion_confirmation(by: @owner, verified_email: @owner.email)
    assert @confirmation
    assert destroy
    assert_not @owner.workspaces.exists?(@workspace.id)
    assert_not @owner.memberships.exists?(@membership.id)
    assert_empty @workspace.approval_changes.reload
    assert @owner.workspaces.exists?(@neighbor.id)
  end

  test "historical usage counts even when its agent is gone" do
    assert_refused @workspace.model_usages.create!(agent_name: "Former agent", model: Agent.models.first)
  end

  test "a neighbor's payer reference and payer history each prevent deletion" do
    @neighbor.update!(payer: @workspace)
    assert_refused @neighbor
    @neighbor.update!(payer: nil)
    assert_refused @neighbor.model_usages.create!(agent_name: "Neighbor agent", model: Agent.models.first, payer: @workspace)
  end

  test "a retained saved sign-in grant counts even after its agent is elsewhere" do
    grant = @workspace.saved_sign_in_grants.create!(agent: agent_in(@neighbor), grantor: @owner, vault_scope: "example",
      vault_item_id: "synthetic", saved_site_origin: "https://bank.example", item_name: "Synthetic sign-in")
    assert_refused grant
  end

  test "a retained notification preference counts even after its agent is elsewhere" do
    Agent::NotificationPreference.insert!({ membership_id: @membership.id, agent_id: agent_in(@neighbor).id, enabled: false })
    assert_refused @membership.notification_preferences.sole
  end

  test "retained caller workspace provenance prevents deletion" do
    assert_refused Agent::VoiceCall.create!(agent: agent_in(@neighbor), body_digest: "synthetic", delivery_id: "synthetic",
      matched_workspace_id: @workspace.id)
  end

  test "retained caller membership provenance prevents deletion" do
    assert_refused Agent::VoiceCall.create!(agent: agent_in(@neighbor), body_digest: "synthetic", delivery_id: "synthetic",
      matched_membership_id: @membership.id)
  end

  test "a retained report prevents deletion" do
    call = Agent::VoiceCall.create!(agent: agent_in(@neighbor), body_digest: "synthetic", delivery_id: "synthetic")
    assert_refused Agent::VoiceCall::Report.create!(voice_call: call, workspace_id: @workspace.id, actor_id: @owner.id)
  end

  test "configuration and the owner's saved contact details count" do
    { campfire_url: "https://chat.example.com", campfire_vault_entry: "Synthetic Campfire",
      passbolt_private_key: "synthetic", passbolt_passphrase: "synthetic", passbolt_url: "https://vault.example.com",
      voipms_vault_entry: "Synthetic SMS", concourse_home: "office", payer_id: @neighbor.id,
      instructions: "Help.", app_name: "Spare", link_host: "other.example.com", accent_hue: 142,
      approval_policy: "ask", own_instruction_approval: false, computer_cpus: 1, computer_memory_mib: 512,
      computer_disk_mib: 4096, disabled_tools: [ "send_email" ], asks_every: [ "send_email" ] }.each do |column, value|
      @workspace.update_column(column, value) # Isolate the column, including partial configuration.
      assert_refused @workspace
      @workspace.update_column(column, Workspace.column_defaults.fetch(column.to_s))
    end
    assert_refused @membership.tap { it.update!(phone_number: "2025550100") }
  end

  test "sealed instructions count even when they decrypt to the database default" do
    type = Workspace.type_for_attribute("instructions")
    sealed = ActiveRecord::Encryption::Encryptor.new.encrypt("", key_provider: type.key_provider)
    Workspace.with_connection do |db|
      db.execute("UPDATE workspaces SET instructions = #{db.quote(sealed)} WHERE id = #{db.quote(@workspace.id)}")
    end

    assert_equal "", @workspace.reload.instructions
    assert_refused @workspace
  end

  test "a refused workspace delete rolls back the membership delete" do
    refuse_workspace_delete(@workspace) do
      Workspace.transaction(requires_new: true) do
        assert_raises(ActiveRecord::StatementInvalid) { destroy }
        assert_equal @membership, @workspace.reload.memberships.sole
      end
    end
  end

  test "workspace and membership references in the schema have been reviewed for deletion" do
    references = Workspace.with_connection do |connection|
      connection.tables.flat_map do |table|
        by_column = connection.columns(table).filter_map do |column|
          [ table, column.name ] if column.name.match?(/(?:workspace|membership)_id\z/) || column.name == "payer_id"
        end
        by_foreign_key = connection.foreign_keys(table).filter_map do |key|
          [ table, key.column ] if %w[ workspaces workspace_memberships ].include?(key.to_table)
        end
        by_column | by_foreign_key
      end.sort
    end
    assert_equal [
      %w[ agent_notification_preferences membership_id ], %w[ agent_revisions instruction_workspace_id ],
      %w[ agent_voice_call_reports workspace_id ], %w[ agent_voice_calls matched_membership_id ], %w[ agent_voice_calls matched_workspace_id ],
      %w[ agent_voice_calls pending_report_workspace_id ],
      %w[ agents workspace_id ], %w[ mcp_servers workspace_id ], %w[ model_usages payer_id ], %w[ model_usages workspace_id ],
      %w[ saved_sign_in_grants workspace_id ], %w[ workspace_agent_setups workspace_id ],
      %w[ workspace_approval_changes workspace_id ],
      %w[ workspace_campfire_rooms workspace_id ], %w[ workspace_contact_routes workspace_id ],
      %w[ workspace_imports workspace_id ], %w[ workspace_install_connectors workspace_id ], %w[ workspace_invitations workspace_id ],
      %w[ workspace_mail_domains workspace_id ], %w[ workspace_memberships workspace_id ],
      # Hashed recipients for the self-serve daily cap: they go with the workspace (dependent: :delete_all, on_delete: :cascade).
      %w[ workspace_outbound_contacts workspace_id ], %w[ workspace_proposals workspace_id ],
      %w[ workspace_revisions workspace_id ], %w[ workspaces payer_id ]
    ], references, "Review each new reference in Workspace::Deletable before it can be lost or orphaned"
  end

  private
    def agent_in(workspace)
      workspace.agents.create!(user: @owner, name: "Synthetic agent", instructions: "Help.", model: Agent.models.first)
    end

    def destroy(verified_email: @owner.email)
      @workspace.destroy_if_empty(by: @owner, verified_email: verified_email, confirmation: @confirmation, confirm_name: @workspace.name)
    end

    def assert_refused(*records)
      states = records.map { it.reload.attributes }
      refute_predicate @workspace.reload, :deletable?
      refute destroy
      assert_equal @membership, @workspace.reload.memberships.find(@membership.id)
      assert_equal states, records.map { it.reload.attributes }
    end
end
