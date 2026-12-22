require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/caldav_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# A conversation's row, in the sidebar and in the agents page's list, says
# what its newest waiting card asks in the card's own words, as the card, the
# bar above the box and Needs you do. Seen live after #909: the bar said "Wake
# Jane once, Sun 6 Dec at 09:00?" while both rows still said "Allow add
# routine?", as the list hands each row its title (Workspace::Group::Tree).
class RowSaysCardTitleTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include CaldavTestHelper
  include VoipmsTestHelper

  setup do
    install_sidecar_settings
    install_voipms_settings
    install_caldav
    sign_in_via_ajent
    claim_username
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the signed-in person
    @user.agents.sole.update!(phone_number: "6475550123", asks_every_text: true)
    @conversation = create_conversation(@user.agents.sole)
    # A one-off routine asks nothing now; a text that asks every time has its own title.
    arguments = { "to" => "4165550199", "body" => "Your parcel is here." }
    payload = invocation_payload(@conversation, tool: "send_text", arguments: arguments, call_id: "text_1")
    Invocation.receive(@conversation, task_id: payload[:taskId], call_id: payload[:callId], tool: "send_text", arguments: arguments, digest: payload[:digest])
    @card = @conversation.invocations.find_by!(call_id: "text_1")
    assert @card.awaiting_person?, "a text waits for the person"
    @title = Invocation::Card.new(@card).title
    assert_not_equal @card.card_title, @title, "the card has a title of its own"
  end

  teardown do
    remove_voipms_settings
    remove_caldav
    remove_sidecar_settings
  end

  test "the agents page's list row says the card's own title" do
    get conversations_path(lens: "list")

    assert_response :success
    assert_row_says_the_card_title
  end

  test "the sidebar row says the card's own title" do
    get conversation_page_path(@conversation)

    assert_response :success
    assert_row_says_the_card_title
  end

  private
    def assert_row_says_the_card_title
      previews = css_select("##{ActionView::RecordIdentifier.dom_id(@conversation, :row)} .conversation-row__preview").map { it.text.squish }
      assert previews.any?, "the conversation has a row"
      assert_equal [ @title ], previews.uniq
      assert previews.none? { it.include?(@card.card_title) }, previews.inspect
    end
end
