require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"
require_relative "../test_helpers/caldav_test_helper"

# One waiting card has one title wherever the person reads it: the card,
# Needs you, the bar above the box, and the conversation's row in the sidebar
# and the list. Seen live, a reminder's card asked "Wake Jane once, Sun 6 Dec
# at 09:00?" while the bar and the row asked "Allow add routine?", and Needs
# you added its raw time after the title.
class OneTitlePerCardTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, VoipmsTestHelper, CaldavTestHelper

  setup do
    install_sidecar_settings
    install_voipms_settings
    install_caldav
    sign_in_via_ajent
    claim_username
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the signed-in person
    @agent = @user.agents.sole
    @agent.update!(phone_number: "6475550123", asks_every_text: true, caldav_username: "agent-1", caldav_password: "app-password")
    @conversation = create_conversation(@agent)
    @invocation = ask_to_text("4165550199", "Your parcel is here.", call_id: "send_1")
    @title = Invocation::Card.new(@invocation).title
    assert_not_equal @invocation.card_title, @title, "the call has a title of its own"
  end

  teardown do
    remove_caldav
    remove_voipms_settings
    remove_sidecar_settings
  end

  test "the bar above the box and the conversation's row say the card's own title" do
    bar = Nokogiri::HTML5.fragment(ApplicationController.render(partial: "conversations/needs_you", locals: { conversation: @conversation }))

    assert_equal @title, bar.at_css(".needs-you__title").text
    assert_equal @title, @conversation.waiting_for
  end

  test "Needs you never adds a raw machine time after a card's title" do
    at = 1.week.from_now.strftime("%Y-%m-%dT%H:%M") # a fixed date stops waiting once it has passed
    arguments = { "at" => at, "prompt" => "Wake Jane." }
    payload = invocation_payload(@conversation, tool: "add_routine", arguments: arguments, call_id: "routine_1")
    Invocation.receive(@conversation, task_id: payload[:taskId], call_id: payload[:callId], tool: "add_routine", arguments: arguments, digest: payload[:digest])
    routine = @conversation.invocations.find_by!(call_id: "routine_1")
    assert routine.awaiting_person?, "a routine waits for the person"

    get approvals_path

    preview = css_select("##{ActionView::RecordIdentifier.dom_id(routine, :waiting)} .conversation-row__preview").text
    assert preview.start_with?(Invocation::Card.new(routine).title), preview
    assert_not_includes preview, at
    assert_includes css_select("##{ActionView::RecordIdentifier.dom_id(@invocation, :waiting)} .conversation-row__preview").text, " · 4165550199", "other details still show"
  end

  test "a self-serve owner's repeating wake-up says Set a reminder? on the card and on Needs you; an ordinary owner's keeps Allow add routine?" do
    arguments = { "schedule" => "every day at 8am", "prompt" => "Brief me." }
    payload = invocation_payload(@conversation, tool: "add_routine", arguments: arguments, call_id: "routine_2")
    Invocation.receive(@conversation, task_id: payload[:taskId], call_id: payload[:callId], tool: "add_routine", arguments: arguments, digest: payload[:digest])
    routine = @conversation.invocations.find_by!(call_id: "routine_2")
    assert routine.awaiting_person?

    { false => "Allow add routine?", true => "Set a reminder?" }.each do |self_serve, title|
      @agent.workspace.update!(self_serve: self_serve)
      get approval_path(routine)
      assert_select ".approval .ui-card__title", text: title
      get approvals_path
      assert css_select("##{ActionView::RecordIdentifier.dom_id(routine, :waiting)} .conversation-row__preview").text.start_with?(title)
    end
    assert_no_match(/add routine/i, response.body)
  end

  private
    def ask_to_text(to, body, call_id:)
      arguments = { "to" => to, "body" => body }
      payload = invocation_payload(@conversation, tool: "send_text", arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: payload[:callId], tool: "send_text", arguments: arguments, digest: payload[:digest])
      @conversation.invocations.find_by!(call_id: payload[:callId])
    end
end
