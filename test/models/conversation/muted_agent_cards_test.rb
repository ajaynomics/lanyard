require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/voipms_test_helper"

# 1a: a member who turned an agent off in Settings, Notifications
# (Agent::NotificationPreference, enabled false) hears of none of its cards while another member who hears from it can
# answer: no notice or mail (as before), no text, and nothing in Needs you or the badge. Where nobody else who hears
# from it can answer, the card still reaches her as today, so it is never lost.
class Conversation::MutedAgentCardsTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper

  setup do
    install_voipms_settings
    @olive, @lee = %w[ Olive Lee ].map { create_user(name: it, email: "#{it.downcase}@example.test") }
    home = Workspace.make(name: "Household", owner: @olive)
    home.memberships.create!(user: @lee, role: "member")
    @desk = @olive.start_agent("Desk", defer_setup_jobs: true)
    assert @desk.move_to(home, by: @olive)
    @desk.update_columns(phone_number: "6475550123")
    { @olive => "6045550198", @lee => "6045550199" }.each do |person, cell|
      ApprovalPhone.create!(user: person, agent: @desk, number: cell, confirmed_at: Time.current, texts_agreed_at: Time.current)
      person.update!(when_missed: "text")
    end
    @conversation = @desk.reload.conversation
  end
  teardown { remove_voipms_settings }

  test "a member who turned the agent off gets none of its cards by text, in Needs you or on the badge, while another who hears from it can answer" do
    turn_off(@olive)
    card = open_card("forget_note", { "key" => "trip" })
    assert card.approvable_by?(@lee)

    assert ApprovalText.exists?(invocation: card, user: @lee), "the one who hears is texted"
    assert_not ApprovalText.exists?(invocation: card, user: @olive), "she turned it off: no text"
    assert_includes @lee.reload.needs_you, card
    assert_not_includes @olive.reload.needs_you, card
    assert_equal [ 0, 1 ], [ @olive.needs_you_count, @lee.needs_you_count ]
    assert_equal({ @olive => 0, @lee => 1 }, User.needs_you_counts(User.where(id: [ @olive.id, @lee.id ])))
  end

  test "with nobody's agent turned off, every member who hears from it is texted and lists the card, as before" do
    card = open_card("forget_note", { "key" => "trip" })

    assert_equal [ true, true ], [ @olive, @lee ].map { ApprovalText.exists?(invocation: card, user: it) }
    assert_equal [ [ card ], [ card ] ], [ @olive, @lee ].map { it.reload.needs_you.to_a }
    assert_equal({ @olive => 1, @lee => 1 }, User.needs_you_counts(User.where(id: [ @olive.id, @lee.id ])))
  end

  test "with everyone else who hears from the agent turned off too, its card still reaches her as today" do
    turn_off(@olive)
    turn_off(@lee)
    card = open_card("forget_note", { "key" => "trip" })

    assert ApprovalText.exists?(invocation: card, user: @olive), "nobody else to answer: texted as before"
    assert_includes @olive.reload.needs_you, card
    assert_equal 1, @olive.needs_you_count
    assert_equal 1, User.needs_you_counts(User.where(id: @olive.id))[@olive]
  end

  test "a card only she may answer still reaches her with the agent turned off, though another member hears from it" do
    turn_off(@olive)
    card = open_card("change_yourself", { "scope" => "workspace", "instructions" => "Keep it brief." })
    assert_equal [ true, false ], [ card.approvable_by?(@olive), card.approvable_by?(@lee) ], "the owner's alone"

    assert_includes @olive.reload.needs_you, card
    assert_equal 1, @olive.needs_you_count
    assert_equal 1, User.needs_you_counts(User.where(id: @olive.id))[@olive]
  end

  private
    def turn_off(person) = @desk.workspace.memberships.find_by!(user: person).set_notification_preference!(@desk, false)

    def open_card(tool, arguments)
      @conversation.invocations.create!(task_id: "7", call_id: "call-#{tool}", tool_name: tool, arguments:, digest: "d",
        state: "awaiting_person", expires_at: 1.hour.from_now).tap { @conversation.notify_needs_you(it) }
    end
end
