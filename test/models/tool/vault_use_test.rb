require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/passbolt_test_helper"

# While an agent is assigned, vault-use
# cards name the workspace owner alone, ignore Always, and hide standing grants.
# In an ordinary 2-person shared workspace or after the take, normal rules apply.
class Tool::VaultUseTest < ActiveSupport::TestCase
  include AgentTestHelper, PassboltTestHelper

  VAULT_USES = {
    "sign_in_with_saved_password" => { "name" => "Bank" },
    "call_api_with_saved_key" => { "name" => "Bank", "method" => "GET", "path" => "/v1/accounts" },
    "ask_outside_for_sign_in" => { "name" => "Bank", "to" => "lawyer@example.test" }
  }.freeze
  PLAN = { "key" => "sk-ant-oat01-#{"b" * 40}" }.freeze

  setup do
    @alice, @bob = %w[ Alice Bob ].map { create_user(name: it) }
    @desk = @alice.start_agent("Desk", defer_setup_jobs: true)
    @desk.update_column(:model, "anthropic/claude-made-up")
    install_fake_passbolt
    @desk.update!(tool_names: @desk.tool_names | %w[ call_api_with_saved_key ])
    @desk.create_computer!(provider: "sprites", state: "on")
  end
  teardown { remove_fake_passbolt }

  test "while assigned, only the owner allows vault use; after the take, normal rules apply" do
    with_setting(:pi_durable, :computers, %w[ sprites ]) do
      @desk.assign_to(@bob.email, by: @alice)
      cards = VAULT_USES.map.with_index { |(tool, arguments), i| card(tool, arguments, "toolu_#{i}") }
      assert_equal VAULT_USES.keys, cards.map { it.tool_class&.tool_name }, "each tool is offered"

      assert_equal [ [ true, false ] ] * VAULT_USES.size, cards.map { [ it.approvable_by?(@alice), it.approvable_by?(@bob) ] }
      cards.each { |invocation| assert_raises(Invocation::NotTheApprover) { invocation.approve!(by: @bob) } }
      other = card("forget_note", { "key" => "x" }, "toolu_n")
      assert_equal "forget_note", other.tool_class&.tool_name
      assert other.approvable_by?(@bob), "any other card: any member"

      cards.last.approve!(by: @alice)
      assert_equal "approve", cards.last.reload.approval.decision

      @bob.personal_workspace.credentials.create!(kind: "claude_sub", name: "Bob's plan", secret: PLAN)
      assert @desk.reload.take(by: @bob)
      assert_nil @desk.reload.assignee
      reloaded = cards.first.reload
      assert_equal [ true, true ], [ reloaded.approvable_by?(@alice), reloaded.approvable_by?(@bob) ], "normal rules after take"
      reloaded.approve!(by: @bob)
      assert_equal "approve", reloaded.reload.approval.decision
    end
  end

  test "an ordinary 2-person shared workspace leaves its vault's cards to any member" do
    with_setting(:pi_durable, :computers, %w[ sprites ]) do
      home = Workspace.make(name: "Household", owner: @alice)
      home.memberships.create!(user: @bob, role: "member")
      @desk.move_to(home, by: @alice)

      assert_nil @desk.reload.assignee
      cards = VAULT_USES.map.with_index { |(tool, arguments), i| card(tool, arguments, "toolu_u#{i}") }
      assert_equal VAULT_USES.keys, cards.map { it.tool_class&.tool_name }
      assert_equal [ true ] * VAULT_USES.size, cards.map { it.approvable_by?(@bob) }
    end
  end

  test "while assigned, saved keys ignore Always and hide it, and saved passwords ignore and hide standing grants" do
    with_setting(:pi_durable, :computers, %w[ sprites ]) do
      @desk.permissions.create!(tool_name: "call_api_with_saved_key", recipient: "Bank", granted_by: @alice)
      assert_equal %w[ recipient ], card("call_api_with_saved_key", VAULT_USES["call_api_with_saved_key"], "toolu_a0").always_choices
      unassigned_api = pending_card("call_api_with_saved_key", VAULT_USES["call_api_with_saved_key"], "toolu_a1")
      unassigned_api.advance
      assert_equal "running", unassigned_api.reload.state

      shared = Workspace.make(name: "Solo", owner: @alice)
      @desk.move_to(shared, by: @alice)
      install_screen_vault
      unassigned_pw = prepare_screen_card("toolu_pw0")
      assert unassigned_pw.saved_sign_in.offer?, "standing grant offered unassigned"
      unassigned_pw.saved_sign_in.grant!(by: @alice, verified_email: @alice.email)
      assert_equal 1, @desk.reload.saved_sign_in_grants.count

      @desk.assign_to(@bob.email, by: @alice)
      assert_equal shared, @desk.reload.workspace

      assigned_api = pending_card("call_api_with_saved_key", VAULT_USES["call_api_with_saved_key"], "toolu_a2")
      assigned_api.advance
      assert_equal "awaiting_person", assigned_api.reload.state
      assert_equal @alice, assigned_api.approver
      assert_empty assigned_api.always_choices

      assigned_pw = prepare_screen_card("toolu_pw1")
      assert_equal "awaiting_person", assigned_pw.reload.state
      assert_equal @alice, assigned_pw.approver
      assert_not assigned_pw.saved_sign_in.offer?
      assert_raises(Invocation::Conflict) { assigned_pw.saved_sign_in.grant!(by: @alice, verified_email: @alice.email) }
    end
  end

  private
    def card(tool, arguments, call_id)
      @desk.reload.conversation.invocations.create!(task_id: "7", call_id:, tool_name: tool, arguments:, digest: "d",
        state: "awaiting_person", expires_at: 1.hour.from_now)
    end

    def pending_card(tool, arguments, call_id)
      @desk.reload.conversation.invocations.create!(task_id: "7", call_id:, tool_name: tool, arguments:, digest: "d",
        state: "pending", expires_at: 1.hour.from_now)
    end

    def install_screen_vault
      Rails.application.config.x.passbolt[:url] = "https://passwords.example.test"
      entry = { "id" => "22222222-2222-4222-8222-222222222222", "name" => "Bank",
        "uri" => "https://bank.example.test/login", "uris" => [ "https://bank.example.test/login" ] }
      install_fake_native_vault do |operation, _id, _answers, include_vault_user: false, **|
        with_user = include_vault_user ? entry.merge("vault_user_id" => "11111111-1111-4111-8111-111111111111") : entry
        operation == "list" ? [ with_user ] : with_user
      end
    end

    def prepare_screen_card(call_id)
      inv = @desk.reload.conversation.invocations.create!(task_id: "7", call_id:, tool_name: "sign_in_with_saved_password",
        arguments: { "name" => "Bank" }, digest: "d", state: "pending", expires_at: 10.minutes.from_now,
        saved_sign_in_check: { "challenge" => "proof-#{call_id}" })
      first = inv.saved_sign_in.reply({})
      inv.saved_sign_in.reply("screenProof" => first[:challenge], "screenCheck" => Tool::SignInWithSavedPassword::SCREEN_CHECK,
        "screenTarget" => { "origin" => "https://bank.example.test", "tab" => "t1", "root" => "r1/l1", "frames" => [ "r1/l1" ] })
      inv.reload
    end
end
