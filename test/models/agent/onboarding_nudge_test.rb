require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/voipms_test_helper"
require_relative "../../test_helpers/email_test_helper"

# Her follow-ups while setting up isn't done (Agent::Onboarding#nudge!): one a
# day after her welcome, one three days after, and never a third; only between
# 8:00 and 21:00 where her agent is; never to a cell that texted STOP; and none
# once everything is done.
class Agent::OnboardingNudgeTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper, EmailTestHelper, ActionMailer::TestHelper

  CELL = "6045550199"
  ZONE = "Eastern Time (US & Canada)"

  setup do
    install_voipms_settings
    @texts = stub_voipms
    @owner = create_user(name: "Robin")
    @agent = @owner.agents.sole
    @agent.update_columns(phone_number: "6475550123", time_zone: ZONE)
    # Self-serve, so her Google link is the welcome email's, opened with no sign-in (Agent::GmailConnect.link).
    @agent.workspace.update_columns(self_serve: true)
    ApprovalPhone.create!(user: @owner, agent: @agent, number: CELL, confirmed_at: Time.current, texts_agreed_at: Time.current)
  end
  teardown { remove_voipms_settings }

  test "the first follow-up a day after her welcome, the second three days after, and never a third" do
    welcomed(at: 10)
    at(23.hours) { assert_not nudge!, "not before a day" }
    at(24.hours) { assert nudge! }
    at(25.hours) { assert_not nudge!, "once" }
    at(71.hours) { assert_not nudge!, "not before three days" }
    at(72.hours) { assert nudge! }
    [ 73.hours, 96.hours, 30.days ].each { |later| at(later) { assert_not nudge!, "never a third" } }
    link = texts_to_cell.first[%r{https?://\S+/connect/google/\S+}]
    assert link, "her link to connect Google: #{texts_to_cell.first}"
    # The second, past one SMS, goes whole as one MMS; the link stays whole.
    assert_equal [ "I'm ready to start work for you. I just need you to connect your Google account: #{link}",
                   "Still ready when you are. To get me going, connect your Google account: #{texts_to_cell.last[%r{https?://\S+}]} I won't text about this again." ],
      texts_to_cell
  end

  test "nothing between 21:00 and 8:00 where her agent is: one due at night waits for 8:00" do
    welcomed(at: 22)
    at(24.hours) { assert_not nudge!, "22:00 there" }
    at(33.hours) { assert_not nudge!, "7:00 there" }
    at(34.hours) { assert nudge!, "8:00 there" }
    assert_equal 1, texts_to_cell.size
  end

  test "none to a cell that texted STOP" do
    welcomed(at: 10)
    @agent.update!(texts_stopped: [ CELL ])
    [ 24.hours, 72.hours ].each { |later| at(later) { assert_not nudge! } }
    assert_empty texts_to_cell
  end

  test "none once every step is done" do
    welcomed(at: 10)
    @agent.workspace.mcp_servers.create!(user: @owner, name: "calendar", **McpServer.gallery_attributes(:calendar),
      oauth_tokens: { "access_token" => "synthetic-access" })
    assert_empty Agent::Onboarding.new(@agent.reload).missing

    [ 24.hours, 72.hours ].each { |later| at(later) { assert_not nudge! } }
    assert_empty texts_to_cell
  end

  test "the every-minute sweep nudges an owner whose follow-up is due, and leaves alone one welcomed long ago" do
    welcomed(at: 10)
    other = create_user(name: "Sam", email: "sam@example.com")
    other.update!(welcomed_at: @start - 10.days)
    at(24.hours) { OnboardingNudgeJob.perform_now }

    assert_equal 1, texts_to_cell.size
    assert_nil other.reload.onboarding_nudged_at
  end

  test "with no confirmed cell, her follow-ups come by email on the same schedule and hours" do
    @owner.approval_phone.update!(confirmed_at: nil, code: "123456", code_sent_at: Time.current)
    with_mail do
      welcomed(at: 22, stamp: :welcome_emailed_at)
      at(24.hours) { assert_not nudge!, "22:00 there" }
      at(34.hours) { assert nudge!, "8:00 there" }
      at(72.hours) { assert_not nudge!, "22:00 there again" }
      at(82.hours) { assert nudge!, "8:00 there" }
      at(30.days) { assert_not nudge!, "never a third" }
    end
    assert_empty texts_to_cell
    assert_equal [ [ @owner.email ] ] * 2, mails.map(&:to)
    setup = URI.join(DurableAssistants.config(:app, :url).to_s, "/setup").to_s
    assert_equal [ "Ready to start when you are", "Still ready to start" ], mails.map(&:subject)
    assert_equal "I’m ready to start work for you. I just need you to confirm your phone and connect your Google account.\n\n#{setup}\n",
      mails.first.body.to_s.gsub("\r\n", "\n")
    assert_equal "I haven’t been able to start yet. When you have a moment, please confirm your phone and connect your Google account.\n\n#{setup}\n\n" \
      "This is my last reminder.\n", mails.last.body.to_s.gsub("\r\n", "\n")
  end

  test "a confirmed cell that agreed to no texts gets her follow-ups by email" do
    @owner.approval_phone.update!(texts_agreed_at: nil)
    with_mail do
      welcomed(at: 22, stamp: :welcome_emailed_at)
      at(34.hours) { assert nudge! }
    end
    assert_empty texts_to_cell
    assert_equal [ [ @owner.email ] ], mails.map(&:to)
  end

  test "a cell that texted STOP gets no email instead" do
    @agent.update!(texts_stopped: [ CELL ])
    with_mail do
      welcomed(at: 10)
      at(24.hours) { assert_not nudge! }
    end
    assert_empty mails
  end

  test "her steps are joined as words are: one, a and b, a, b and c, with no comma before and" do
    assert_equal "confirm your phone", Agent::Onboarding.joined([ "confirm your phone" ])
    assert_equal "confirm your phone and connect your Google account", Agent::Onboarding.joined([ "confirm your phone", "connect your Google account" ])
    assert_equal "a, b and c", Agent::Onboarding.joined(%w[ a b c ])
  end

  test "her Google connected, the one step left is her phone, and the email links where she confirms it" do
    @owner.approval_phone.update!(confirmed_at: nil, code: "123456", code_sent_at: Time.current)
    @agent.workspace.mcp_servers.create!(user: @owner, name: "calendar", **McpServer.gallery_attributes(:calendar),
      oauth_tokens: { "access_token" => "synthetic-access" })
    with_mail do
      welcomed(at: 10, stamp: :welcome_emailed_at)
      at(24.hours) { assert nudge! }
    end
    setup = URI.join(DurableAssistants.config(:app, :url).to_s, "/setup").to_s
    assert_equal "I’m ready to start work for you. I just need you to confirm your phone.\n\n#{setup}\n", mails.sole.body.to_s.gsub("\r\n", "\n")
  end

  # Her rows for the words: a text goes only to a confirmed cell, so it asks only for Google; an email goes only where
  # there is none, so it asks for her phone, with Google or alone; with nothing to ask, nothing goes.
  test "a text never asks her to confirm her phone, only to connect Google" do
    welcomed(at: 10)
    [ 24.hours, 72.hours ].each { |later| at(later) { assert nudge! } }
    assert texts_to_cell.join(" ").include?("connect your Google account")
    assert_not texts_to_cell.join(" ").include?("confirm your phone")
  end

  test "an email asks for her phone, with Google or alone, and never for Google alone: a confirmed cell she can't be texted at gets no email" do
    Rails.application.config.x.voipms.merge!(username: nil, password: nil)
    assert_not @agent.reload.texts?, "her agent can't text"
    with_mail do
      welcomed(at: 10)
      at(24.hours) { assert_not nudge! }
    end
    assert_empty mails
  end

  test "nothing goes when nothing is hers to do" do
    welcomed(at: 10)
    @agent.workspace.mcp_servers.create!(user: @owner, name: "calendar", **McpServer.gallery_attributes(:calendar),
      oauth_tokens: { "access_token" => "synthetic-access" })
    with_mail do
      [ 24.hours, 72.hours, 30.days ].each { |later| at(later) { assert_not nudge! } }
    end
    assert_empty texts_to_cell
    assert_empty mails
  end

  # Her guards on who is sent to: neither spends a follow-up on a text that can't go, nor sends one twice.
  test "a confirmed cell her agent can't text is never attempted, and the follow-up isn't spent" do
    Rails.application.config.x.voipms.merge!(username: nil, password: nil)
    tried = []
    send_text = DurableAssistants::Voipms.method(:send_text)
    DurableAssistants::Voipms.define_singleton_method(:send_text) { |**options| tried << options; send_text.call(**options) }
    welcomed(at: 10)
    at(24.hours) { assert_not nudge! }

    assert_empty tried, "no text attempted"
    assert_nil @owner.reload.onboarding_nudged_at, "nothing recorded"
  ensure
    DurableAssistants::Voipms.define_singleton_method(:send_text, send_text)
  end

  test "a follow-up another sweep claimed after this one read her is not sent again" do
    welcomed(at: 10)
    at(24.hours) do
      onboarding = Agent::Onboarding.new(@agent.reload)
      assert_equal %i[ google ], onboarding.missing, "she is read, not yet nudged"
      User.where(id: @owner.id).update_all(onboarding_nudged_at: Time.current) # tenancy-ok: the other sweep's claim, on her own row
      assert_not onboarding.nudge!, "its read is stale: the claim is taken"
    end
    assert_empty texts_to_cell
  end

  private
    def with_mail
      install_email_settings
      ActionMailer::Base.deliveries.clear
      perform_enqueued_jobs { yield }
    ensure
      remove_email_settings
    end

    def mails = ActionMailer::Base.deliveries.select { it.to == [ @owner.email ] }

    # Welcomed at `hour` o'clock where her agent is, on a fixed day.
    def welcomed(at:, stamp: :welcomed_at)
      @start = ActiveSupport::TimeZone[ZONE].local(2026, 12, 14, at)
      @owner.update!(stamp => @start)
    end

    def at(after, &) = travel_to(@start + after, &)
    def nudge! = Agent::Onboarding.new(@agent.reload).nudge!
    def texts_to_cell = texts_in(@texts.select { it["dst"] == CELL })
end
