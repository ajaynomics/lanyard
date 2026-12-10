require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class SetupToolsApprovalTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include ActiveJob::TestHelper

  TOOLS = %w[ make_workspace make_agent move_agent invite_to_workspace ].freeze

  setup do
    install_sidecar_settings
    @owner, @member = create_user(name: "Olive"), create_user(name: "Milo")
    @workspace = Workspace.create!(name: "Studio")
    @workspace.memberships.create!(user: @owner, role: "owner")
    @workspace.memberships.create!(user: @member, role: "member")
    @agent = @owner.start_agent("Planner", workspace: @workspace)
    @before = @agent.tool_names.sort
    @request_id = SecureRandom.uuid
  end

  teardown { remove_sidecar_settings }

  test "the in-app owner tap alone enqueues the batch and records the approver and before and after" do
    with_setting(:app, :approve_everything, true) do
      assert_no_enqueued_jobs(only: [ ToolEnableJob, ActionMailer::MailDeliveryJob, InvocationWakeJob ]) do
        @card = open_card
        assert_equal @card, open_card
        assert_equal [ @card ], @owner.needs_you
        assert_empty @card.always_choices
        assert_not Invocation::Card.new(@card).small?
        assert_no_tool_changes
      end
      sign_in_as(@owner)
      get approval_path(@card)
      assert_response :success
      assert_select "h2, h3", text: "Enable setup tools for Planner?"
      assert_select ".ui-fields__item", text: /\A(?:Make workspace|Make agent|Move agent|Invite to workspace)\z/, count: 4
      assert_select "button", text: "Allow once", count: 1
      assert_select "button", text: /Always/, count: 0

      assert_no_difference [ "Permission.count", "Workspace.count", "Agent.count", "Workspace::Invitation.count" ] do
        assert_enqueued_jobs 1, only: ToolEnableJob do
          answer @card, "approve"
          assert_response :see_other
        end
        assert_no_tool_changes
        assert_equal @owner, @card.reload.approval.decided_by
        perform_enqueued_jobs only: ToolEnableJob
      end
    end

    assert @card.reload.succeeded?
    assert_equal (@before | TOOLS).sort, @agent.reload.tool_names.sort
    get approval_path(@card)
    assert_response :success
    assert_select ".ui-fields dd", text: "Olive"
    assert_select ".ui-fields dt", text: "Before"
    assert_select ".ui-fields dt", text: "After"

    assert_no_changes -> { @agent.revisions.count } do
      ToolEnableJob.perform_now(@card)
      assert_no_enqueued_jobs(only: ToolEnableJob) { answer @card, "approve" }
    end
    assert_equal @card, open_card
    assert_equal 1, @agent.conversation.invocations.count
  end

  test "denial never runs; a member cannot allow or deny the card" do
    card = open_card
    sign_in_as(@member)
    %w[ approve deny ].each do |decision|
      answer card, decision
      assert_equal "Only Olive can allow this.", flash[:alert]
      assert_nil card.reload.approval
    end
    assert_no_enqueued_jobs(only: ToolEnableJob) do
      sign_in_as(@owner)
      answer card, "deny"
      assert card.reload.denied?
      ToolEnableJob.perform_now(card)
    end
    assert_no_tool_changes
  end

  test "an altered or stale version and a different install refuse without recording approval" do
    card = open_card
    assert_raises(Invocation::StaleApproval) { card.approve!(by: @owner, version: "old") }
    with_setting(:app, :url, "https://other.example.test") do
      assert_raises(Invocation::StaleApproval) { card.approve!(by: @owner, version: card.approval_version) }
    end
    card.update!(arguments: card.arguments.merge("tools" => TOOLS + [ "send_email" ]))
    assert_raises(Invocation::StaleApproval) { card.approve!(by: @owner, version: card.approval_version) }
    assert_nil card.reload.approval
    assert_no_tool_changes
  end

  test "after allowance, new restrictions, an agent move or owner change prevent the entire batch" do
    sign_in_as(@owner)
    card = open_card
    answer card, "approve"
    assert card.reload.approved?
    @workspace.update!(disabled_tools: [ "move_agent" ])
    assert_no_changes -> { @agent.revisions.count } do
      perform_enqueued_jobs only: ToolEnableJob
    end
    assert card.reload.failed?
    assert_no_tool_changes
    @workspace.update!(disabled_tools: [])

    @request_id = SecureRandom.uuid
    card = open_card
    answer card, "approve"
    assert card.reload.approved?
    @agent.move_to(@owner.personal_workspace, by: @owner) or flunk @agent.errors.full_messages.to_sentence
    perform_enqueued_jobs only: ToolEnableJob
    assert card.reload.failed?
    assert_no_tool_changes
    @agent.move_to(@workspace, by: @owner) or flunk @agent.errors.full_messages.to_sentence

    @request_id = SecureRandom.uuid
    card = open_card
    answer card, "approve"
    assert card.reload.approved?
    @workspace.memberships.owner.sole.update!(role: "member")
    @workspace.memberships.find_by!(user: @member).update!(role: "owner")
    perform_enqueued_jobs only: ToolEnableJob
    assert card.reload.failed?
    assert_equal @owner, card.approval.decided_by
    assert_no_tool_changes
  end

  test "a late agent save refusal rolls back the earlier switches and their history" do
    card = open_card
    sign_in_as(@owner)
    answer card, "approve"
    assert card.reload.approved?

    target_id = @agent.id
    rejected = false
    reject_move = ->(agent) do
      if agent.id == target_id && agent.tool_names.include?("move_agent")
        rejected = agent.tool_names.include?("make_workspace") && agent.tool_names.include?("make_agent")
        throw :abort
      end
    end
    Agent.set_callback(:save, :before, reject_move)
    assert_no_changes -> { @agent.revisions.count } do
      perform_enqueued_jobs only: ToolEnableJob
    end
    assert rejected, "the real model refused after the earlier switches"
    assert card.reload.failed?
    assert_no_tool_changes
  ensure
    Agent.skip_callback(:save, :before, reject_move) if reject_move
  end

  test "the settings approval does not approve a later setup call" do
    card = open_card
    sign_in_as(@owner)
    answer card, "approve"
    perform_enqueued_jobs only: ToolEnableJob
    assert card.reload.succeeded?

    invocation = { task_id: "next-turn", call_id: "c1", tool: "make_workspace", arguments: { "name" => "New Studio" } }
    conversation = @agent.reload.conversation
    digest = Invocation.digest_for(conversation, **invocation)
    assert_no_difference "Workspace.count" do
      Invocation.receive(conversation, **invocation, digest: digest)
    end
    setup = conversation.invocations.find_by!(call_id: "c1")
    assert setup.awaiting_person?
    assert_nil setup.approval
  end

  test "the job will not run an unanswered card and the sidecar cannot open one or replay it" do
    card = open_card
    ToolEnableJob.perform_now(card)
    assert card.reload.awaiting_person?
    assert_no_tool_changes

    [ [ card.tool_name, "another-task" ], [ "current_time", card.task_id ] ].each do |tool, task|
      assert_raises(Invocation::Conflict) do
        Invocation.receive(card.conversation, task_id: task, call_id: card.call_id, tool: tool, arguments: card.arguments, digest: card.digest)
      end
    end
    assert_equal [ card ], @agent.conversation.invocations.to_a
  end

  private
    def open_card
      Approval::ToolEnable.open!(workspace: @workspace, agent_id: @agent.id, owner: @owner, request_id: @request_id)
    end

    def sign_in_as(user)
      sign_in_via_ajent(subject: user.oidc_sub, email: user.email, name: user.name)
    end

    def answer(card, decision)
      post conversation_invocation_approval_path(card.conversation, card), params: { decision: decision, version: card.approval_version, from: "approvals" }
    end

    def assert_no_tool_changes
      assert_equal @before, @agent.reload.tool_names.sort
    end
end
