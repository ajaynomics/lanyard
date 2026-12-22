require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# When the sweep ends a stuck run (Conversation#end_stalled), the install's
# alert list (ALERTS__EMAILS) is told, by email, once for that stall: never
# the agent's owner or anyone outside that list.
class ConversationStuckAlertTest < ActiveSupport::TestCase
  include AgentTestHelper
  include ActiveJob::TestHelper

  ALERTS = %w[ ops@example.test lead@example.test ].freeze

  setup do
    install_sidecar_settings
    @conversation = create_conversation(create_user(email: "owner@example.test").agents.sole)
    @conversation.update!(status: "running", execution_status: "running")
    @state = { status: "stalled" }
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({})).to_return { { body: @state.to_json } }
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/cancellations").to_return(body: { cancelled: true }.to_json)
  end
  teardown { remove_sidecar_settings }

  test "a run stalled past the limit tells the alert list who got stuck, where, and in which thread; a moment of it tells no one" do
    started = Time.current.change(usec: 0)
    travel_to(started) { sweep }
    travel_to(started + Conversation::STALL_LIMIT - 1.second) { sweep }
    assert_empty stuck_mails, "a moment of a stall is ordinary"

    travel_to(started + Conversation::STALL_LIMIT + 1.second) { sweep }
    assert_equal "stalled", @conversation.reload.failure

    mails = stuck_mails
    assert_equal ALERTS.map { [ it ] }, mails.map(&:to), "one each, to the alert list alone"
    agent = @conversation.agent
    mails.each do |mail|
      assert_equal "#{agent.name} got stuck on Example", mail.subject
      body = mail.body.to_s
      assert_includes body, "#{agent.name} (agent #{agent.id}), in #{agent.workspace}, stopped making progress in conversation #{@conversation.id}"
      assert_includes body, Rails.application.routes.url_helpers.conversation_page_path(@conversation, only_path: true) # a hash route (routes.rb:463), as notifiable.rb:96 asks it
    end

    travel_to(started + 30.minutes) { sweep }
    assert_equal 2, stuck_mails.size, "an ended run is not told again"
  end

  test "a run quiet past the silence limit is told as stuck too" do
    started = Time.current.change(usec: 0)
    @state = { status: "running" }
    travel_to(started) { sweep }
    travel_to(started + Conversation::QUIET_LIMIT + 1.second) { sweep }
    assert_equal ALERTS.map { [ it ] }, stuck_mails.map(&:to)
  end

  test "a finished turn tells no one, and an empty alert list emails nobody" do
    @conversation.update!(status: "idle", execution_status: "idle")
    @state = { status: "done" }
    travel_to(1.hour.from_now) { sweep }
    assert_empty stuck_mails

    @conversation.update!(status: "running", execution_status: "running", stalled_at: 1.hour.ago)
    @state = { status: "stalled" }
    sweep(alerts: [])
    assert_equal "stalled", @conversation.reload.failure
    assert_empty stuck_mails
  end

  test "two sweeps ending the same stall at once tell it once" do
    @conversation.update!(stalled_at: 1.hour.ago)
    first, second = Conversation.find(@conversation.id), Conversation.find(@conversation.id) # tenancy-ok: two sweeps' own loads of one conversation
    with_alerts do
      first.end_stalled
      second.end_stalled
    end
    assert_equal ALERTS.map { [ it ] }, stuck_mails.map(&:to)
  end

  private
    def sweep(alerts: ALERTS) = with_alerts(alerts) { ConversationRecoveryJob.perform_now }

    # ApplicationMailer.delivery_job is the app's own MailDeliveryJob, a subclass: `only:` matches the class exactly.
    def with_alerts(alerts = ALERTS, &)
      with_setting(:app, :name, "Example") do
        with_setting(:alerts, :emails, alerts) { perform_enqueued_jobs(only: MailDeliveryJob, &) }
      end
    end

    def stuck_mails = ActionMailer::Base.deliveries.select { it.subject.to_s.include?("got stuck") }
end
