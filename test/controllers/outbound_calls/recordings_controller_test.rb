require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/wav_test_helper"

# A placed call's audio plays for its workspace's owner alone, sent from here, never cached
# and never by an Active Storage link. Anyone else (a member of the same workspace, someone in another, someone
# signed out) finds nothing, as if there were no call.
class OutboundCalls::RecordingsControllerTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include WavTestHelper

  setup do
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: test reads the person it signed in
    conversation = create_conversation(@agent)
    invocation = conversation.invocations.create!(task_id: "7", call_id: "call_1", tool_name: "place_call",
      arguments: { "number" => "15555550123", "purpose" => "Say hello." }, digest: "a" * 64, state: :succeeded)
    @call = OutboundCall.create!(invocation:, purpose: "Say hello.")
    @call.audio.attach(io: StringIO.new(wav), filename: "call.wav", content_type: "audio/wav")
  end

  test "its owner hears it: the WAV itself, inline, never cached, from here" do
    get outbound_call_recording_path(@call)
    assert_response :ok
    assert_equal wav, response.body
    assert_equal "audio/wav", response.media_type
    assert_equal "private, no-store", response.headers["Cache-Control"]
    assert_match(/\Ainline/, response.headers["Content-Disposition"])
    assert_equal "bytes", response.headers["Accept-Ranges"]
    assert_nil response.location, "no redirect to a stored file's link"
  end

  test "a player that asks for part of it gets that part, as Safari's does to seek" do
    get outbound_call_recording_path(@call), headers: { "Range" => "bytes=0-3" }
    assert_response :partial_content
    assert_equal "RIFF", response.body
    assert_equal "bytes 0-3/#{wav.bytesize}", response.headers["Content-Range"]
    assert_equal "private, no-store", response.headers["Cache-Control"]

    get outbound_call_recording_path(@call), headers: { "Range" => "bytes=#{wav.bytesize + 10}-" }
    assert_response :range_not_satisfiable
  end

  # A Range header that isn't one is ignored, as HTTP says: the whole file.
  test "a malformed range gets the whole file" do
    get outbound_call_recording_path(@call), headers: { "Range" => "bytes=abc" }
    assert_response :ok
    assert_equal wav, response.body
  end

  # The owner reaches every agent in her workspace (User#agents), a member's too.
  test "its owner hears a call placed from a member's thread in her workspace" do
    member = create_user(name: "Bob")
    @agent.workspace.memberships.create!(user: member, role: "member")
    helper = @agent.workspace.agents.create!(@agent.attributes.slice(*%w[ instructions model thinking_level time_zone tool_names capabilities ])
      .merge("user_id" => member.id, "name" => "Bob's helper"))
    theirs = create_conversation(helper, durable_id: "13")
    invocation = theirs.invocations.create!(task_id: "8", call_id: "call_2", tool_name: "place_call",
      arguments: { "number" => "15555550124", "purpose" => "Say hello." }, digest: "b" * 64, state: :succeeded)
    call = OutboundCall.create!(invocation:, purpose: "Say hello.")
    call.audio.attach(io: StringIO.new(wav), filename: "call.wav", content_type: "audio/wav")

    get outbound_call_recording_path(call)
    assert_response :ok
    assert_equal wav, response.body
  end

  # The card asks for its player, each viewer for themselves (OutboundCalls::PlayersController): what a broadcast
  # draws is the same for everyone, so it can't carry the owner's.
  test "the player is the owner's alone; anyone else's frame is empty, the same as for no call" do
    get outbound_call_player_path(@call)
    assert_response :ok
    player = css_select("turbo-frame##{ActionView::RecordIdentifier.dom_id(@call, :player)} audio").sole
    assert player.key?("controls")
    assert_equal "none", player["preload"]
    assert_equal outbound_call_recording_path(@call), player["src"]
    assert_equal "private, no-store", response.headers["Cache-Control"]

    @agent.workspace.memberships.create!(user: create_user(name: "Bob"), role: "member")
    sign_in_via_ajent(name: "Bob", subject: "sub-bob", email: "bob@example.com")
    get outbound_call_player_path(@call)
    assert_response :ok
    assert_select "turbo-frame##{ActionView::RecordIdentifier.dom_id(@call, :player)}", count: 1
    assert_select "audio", count: 0
    member_frame = css_select("turbo-frame").sole.to_html

    get outbound_call_player_path(0)
    assert_response :ok
    assert_select "audio", count: 0
    assert_equal member_frame.sub(ActionView::RecordIdentifier.dom_id(@call, :player), "player_outbound_call_0"), css_select("turbo-frame").sole.to_html

    reset!
    get outbound_call_player_path(@call)
    assert_response :ok
    assert_select "audio", count: 0
  end

  test "Active Storage's own link to it opens nothing, even for its owner" do
    get rails_blob_path(@call.audio, disposition: :inline)
    follow_redirect! while response.redirect?
    assert_response :not_found
  end

  test "a member of the same workspace finds nothing" do
    @agent.workspace.memberships.create!(user: create_user(name: "Bob"), role: "member")
    sign_in_via_ajent(name: "Bob", subject: "sub-bob", email: "bob@example.com")
    get outbound_call_recording_path(@call)
    assert_response :not_found
    assert_empty response.body
  end

  test "someone in another workspace, and someone signed out, find nothing" do
    create_user(name: "Carol")
    sign_in_via_ajent(name: "Carol", subject: "sub-carol", email: "carol@example.com")
    get outbound_call_recording_path(@call)
    assert_response :not_found

    reset!
    get outbound_call_recording_path(@call)
    assert_response :not_found
    assert_nil response.location, "not sent to sign in: nothing says a call is there"
  end

  test "a call with no audio, or none at that number, finds nothing" do
    @call.audio.purge
    get outbound_call_recording_path(@call)
    assert_response :not_found
    get outbound_call_recording_path(0)
    assert_response :not_found
  end
end
