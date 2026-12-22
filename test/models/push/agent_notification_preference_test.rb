require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/email_test_helper"
require_relative "../../test_helpers/push_test_helper"

class Push::AgentNotificationPreferenceTest < ActiveSupport::TestCase
  include AgentTestHelper
  include EmailTestHelper
  include PushTestHelper
  include ActiveJob::TestHelper

  setup do
    install_push_settings
    install_email_settings
    @aster, @fern, @moss = %w[ Aster Fern Moss ].map { create_user(name: it) }
    @workspace = Workspace.create!(name: "Household")
    @aster_member = @workspace.memberships.create!(user: @aster, role: "owner")
    @fern_member, @moss_member = [ @fern, @moss ].map { @workspace.memberships.create!(user: it, role: "member") }
    @agent = @aster.start_agent("Scout", workspace: @workspace)
    @conversation = create_conversation(@agent)
    ActionMailer::Base.deliveries.clear
  end

  teardown do
    remove_email_settings
    remove_push_settings
    ActionMailer::Base.deliveries.clear
  end

  test "one person gets Aster On, not Fern Off, and Moss follows the account default" do
    aster, fern, moss = %w[ Aster Fern Moss ].map { @aster.start_agent(it, workspace: @workspace) }
    @aster_member.set_notification_preference!(aster, true)
    @aster_member.set_notification_preference!(fern, false)
    subscribe(@aster)
    assert @aster.push_messages
    assert @aster.push_needs_you
    assert @aster.push_errors

    %w[ reply needs_you error texts ].each do |kind|
      assert_equal [ aster.id, moss.id ], notifying_agents(kind, [ aster, fern, moss ])
    end
    @aster.update!(push_messages: false, push_needs_you: false, push_errors: false)
    %w[ reply needs_you error texts ].each do |kind|
      assert_equal [ aster.id ], notifying_agents(kind, [ aster, fern, moss ])
    end

    @aster.update!(push_needs_you: true)
    assert_equal [ @aster ], recipients("held", agent: nil)
    refute @aster_member.notification_preferences.exists?(agent: moss)
  end

  test "On does not bypass reachability, admission, or membership" do
    prefer(@aster_member, true)
    @aster.update!(push_messages: false)
    assert_empty recipients("reply")
    subscribe(@aster)
    with_setting(:access, :owner, "operator@example.com") do
      assert_empty recipients("reply")
    end
    @agent.move_to(@aster.personal_workspace, by: @aster)
    assert_empty @aster_member.notification_preferences.reload
    assert_empty recipients("reply")
  end

  test "a queued push rechecks the saved choice, membership and original workspace" do
    subscribe(@fern)
    stub_request(:post, ENDPOINT).to_return(status: 201)

    push_to(@fern)
    job = enqueued_jobs.find { it["job_class"] == "Push::DeliveryJob" }
    assert_equal [ @fern_member.id, @fern.id, @workspace.id, @agent.id ], job["notice_scope"]
    assert_equal [ @fern, { kind: "reply", level: "regular", title: "A notice", url: "/", tag: "notice", badge: 0 } ],
      ActiveJob::Arguments.deserialize(job["arguments"])
    prefer(@fern_member, false)
    assert_enqueued_jobs 1, only: Push::DeliveryJob
    perform_enqueued_jobs(only: Push::DeliveryJob)
    assert_not_requested :post, ENDPOINT

    prefer(@fern_member, true)
    push_to(@fern)
    @fern_member.destroy!
    @fern_member = @workspace.memberships.create!(user: @fern, role: "member")
    assert_empty @fern_member.notification_preferences
    perform_enqueued_jobs(only: Push::DeliveryJob)
    assert_not_requested :post, ENDPOINT

    push_to(@fern)
    @fern.update!(push_messages: false)
    perform_enqueued_jobs(only: Push::DeliveryJob)
    assert_not_requested :post, ENDPOINT
    @fern.update!(push_messages: true)

    push_to(@fern)
    destination = @aster.personal_workspace
    destination.memberships.create!(user: @fern, role: "member")
    @agent.move_to(destination, by: @aster)
    perform_enqueued_jobs(only: Push::DeliveryJob)
    assert_not_requested :post, ENDPOINT

    push_to(@fern)
    perform_enqueued_jobs(only: Push::DeliveryJob)
    assert_requested :post, ENDPOINT, times: 1
  end

  test "legacy push and mail arguments still deliver without the new scope" do
    subscribe(@fern)
    stub_request(:post, ENDPOINT).to_return(status: 201)

    perform_enqueued_jobs(only: Push::DeliveryJob) do
      Push::DeliveryJob.perform_later(@fern, { kind: "reply", title: "A notice", url: "/" })
    end
    assert_requested :post, ENDPOINT, times: 1

    perform_enqueued_jobs(only: MailDeliveryJob) do
      AgentMailer.needs_you(@conversation.invocations.create!(task_id: "7", call_id: "notice", tool_name: "send_email", arguments: {}, digest: "d"), to: @moss.email).deliver_later
    end
    assert_equal [ @moss.email ], ActionMailer::Base.deliveries.sole.to
  end

  test "Off suppresses mail, and hides the card where another member hears and can answer it; default still mails without a reachable device" do
    prefer(@aster_member, true)
    prefer(@fern_member, false)
    @moss.update!(push_needs_you: false)
    perform_enqueued_jobs(only: MailDeliveryJob) { waiting_card("1") }
    assert_equal [ @moss.email, @aster.email ].sort, ActionMailer::Base.deliveries.flat_map(&:to).sort
    assert_equal 0, @fern.needs_you_count, "Aster and Moss hear from Scout and can answer it (Invocation#muted_for?, #1580)"
    [ @aster_member, @moss_member ].each { prefer(it, false) }
    assert_equal 1, @fern.needs_you_count, "with no one else to answer it, it is still hers"
    prefer(@aster_member, true)
    @moss_member.set_notification_preference!(@agent, nil)

    ActionMailer::Base.deliveries.clear
    @moss_member.update!(sole_contact: @aster.start_agent("Other", workspace: @workspace))
    subscribe(@aster)
    perform_enqueued_jobs(only: MailDeliveryJob) { waiting_card("2") }
    assert_empty ActionMailer::Base.deliveries
    assert_enqueued_jobs 1, only: Push::DeliveryJob
  end

  test "queued fallback mail rechecks choice, membership and original workspace" do
    waiting_card("1")
    assert_enqueued_jobs 3, only: MailDeliveryJob
    prefer(@aster_member, false)
    @fern_member.destroy!
    @workspace.memberships.create!(user: @fern, role: "member")
    perform_enqueued_jobs(only: MailDeliveryJob)
    assert_equal [ @moss.email ], ActionMailer::Base.deliveries.flat_map(&:to)

    ActionMailer::Base.deliveries.clear
    waiting_card("2")
    assert_enqueued_jobs 2, only: MailDeliveryJob
    @aster.personal_workspace.memberships.create!(user: @moss, role: "member")
    @agent.move_to(@aster.personal_workspace, by: @aster)
    perform_enqueued_jobs(only: MailDeliveryJob)
    assert_empty ActionMailer::Base.deliveries
  end

  test "a preference cannot be created for an agent in another workspace" do
    foreign = @aster.personal_workspace.agents.sole
    preference = @aster_member.notification_preferences.build(agent: foreign, enabled: true)
    refute preference.valid?
    assert_includes preference.errors[:agent], "must be in the member’s workspace"
    assert_empty @aster_member.notification_preferences.reload
  end

  test "an agent notice does not queue for a person outside its workspace" do
    outsider = create_user(name: "Taylor")
    subscribe(outsider)
    assert_no_enqueued_jobs(only: Push::DeliveryJob) { push_to(outsider) }
  end

  private
    def prefer(membership, enabled)
      membership.notification_preferences.find_or_initialize_by(agent: @agent).update!(enabled: enabled)
    end

    def notifying_agents(kind, agents)
      agents.filter_map do |agent|
        clear_enqueued_jobs
        push_to(@aster, kind: kind, agent: agent)
        agent.id if enqueued_jobs.any? { |job| job["job_class"] == "Push::DeliveryJob" }
      end
    end

    def recipients(kind, agent: @agent)
      clear_enqueued_jobs
      [ @aster, @fern, @moss ].each { push_to(it, kind: kind, agent: agent) }
      enqueued_jobs.filter_map do |job|
        ActiveJob::Arguments.deserialize(job["arguments"]).first if job["job_class"] == "Push::DeliveryJob"
      end
    end

    def push_to(user, kind: "reply", agent: @agent)
      Push.deliver(user, kind: kind, agent: agent, title: "A notice", url: "/", tag: "notice")
    end

    def waiting_card(call_id)
      @conversation.invocations.create!(task_id: "7", call_id: call_id, tool_name: "ask_person", arguments: { "question" => "Which?" },
        digest: "d", state: "awaiting_person", expires_at: 1.hour.from_now)
    end
end
