require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/wav_test_helper"

# A placed call's card asks for its player when it shows (OutboundCalls::PlayersController), each viewer for
# themselves. The card is the same for everyone, as a broadcast is: it never holds the owner's player itself, so a
# broadcast drawn during her request can't hand it to a member.
class CallAudioTest < ActionView::TestCase
  include AgentTestHelper
  include WavTestHelper

  setup do
    @owner = create_user
    conversation = create_conversation(@owner.agents.sole)
    @invocation = conversation.invocations.create!(task_id: "7", call_id: "call_1", tool_name: "place_call",
      arguments: { "number" => "15555550123", "purpose" => "Say hello." }, digest: "a" * 64, state: :succeeded)
    @call = OutboundCall.create!(invocation: @invocation, purpose: "Say hello.")
    @call.audio.attach(io: StringIO.new(wav), filename: "call.wav", content_type: "audio/wav")
  end

  teardown { Current.reset }

  test "the card asks for its player lazily, and holds none itself, whoever draws it" do
    member = create_user(name: "Bob")
    @owner.agents.sole.workspace.memberships.create!(user: member, role: "member")
    [ @owner, member, nil ].each do |viewer|
      Current.user = viewer
      html = card
      frame = html.at("turbo-frame##{dom_id(@call, :player)}")
      assert frame, viewer.inspect
      assert_equal outbound_call_player_path(@call), frame["src"]
      assert_equal "lazy", frame["loading"]
      assert_nil html.at("audio"), "no player in the card itself, drawn for #{viewer.inspect}"
    end
  end

  test "another tool's card asks for no player" do
    @invocation.update!(tool_name: "list_notes")
    assert_nil card.at("turbo-frame")
  end

  private
    def card = Nokogiri::HTML5.fragment(render(partial: "invocations/invocation", locals: { invocation: @invocation.reload }))
end
