require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# The typing dots say the agent is at work. A turn that ends, however it ends, takes them away as the thread says so,
# even when the reply can't be pulled yet: a failed turn must not say "Couldn't finish" beside dots still typing.
class TypingDotsTest < ApplicationSystemTestCase
  include AgentTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @agent = @user.agents.sole
    @conversation = create_conversation(@agent)
    @conversation.update_columns(status: "running", execution_status: "running")
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/[^/?]+(\?.*)?\z}).to_return(body: { status: "running" }.to_json)
  end
  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "a turn that fails while its reply can't be pulled takes the dots away as the thread says it stopped" do
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/[^/]+/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    visit conversation_path(@conversation)
    @conversation.receive_frame(seq: 1, busy: true, tail: "", failure: nil)
    assert_selector ".chat__live .ui-typing"

    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/[^/]+/entries}).to_return(status: 503)
    @conversation.receive_frame(seq: 2, busy: false, tail: "", failure: "model_error")
    assert_selector ".chat__status[data-status='error']"
    assert_no_selector ".ui-typing"
  end

  { "finishes" => [ nil, "idle" ], "is stopped" => [ "aborted", "error" ] }.each do |ends, (failure, status)|
    test "a turn that #{ends} while its reply can't be pulled takes the dots away as the thread says so" do
      stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/[^/]+/entries}).to_return(status: 503)
      visit conversation_path(@conversation)
      @conversation.receive_frame(seq: 1, busy: true, tail: "", failure: nil)
      assert_selector ".chat__live .ui-typing"

      @conversation.receive_frame(seq: 2, busy: false, tail: "", failure: failure)
      assert_selector ".chat__status[data-status='#{status}']", visible: :all
      assert_no_selector ".ui-typing"
    end
  end

  # A send stopped before any run (Conversation#stop_for_monthly_ceiling) settles the thread as stopped; one sent again
  # there changes no status (Conversation#settle), and the dots each send puts up still go.
  test "a message stopped before any run, at the monthly limit, takes away the dots its sending put up, every time" do
    @conversation.update_columns(status: "idle", execution_status: "idle")
    @agent.workspace.update!(self_serve: true)
    @agent.workspace.model_usages.create!(agent: @agent, agent_name: @agent.name, model: "anthropic/claude-opus-5-5",
      input: 1_000, output: 100, total_tokens: 1_100, cost: 25)
    submissions = stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/[^/]+/submissions})

    with_setting(:app, :self_serve_monthly_cost_cents, 2000) do
      assert @agent.workspace.over_monthly_ceiling?
      visit conversation_path(@conversation)

      [ "Plan my week", "Are you there?" ].each do |words|
        find("#composer textarea").fill_in(with: words)
        find("#composer textarea").send_keys(:enter)
        assert_selector "#messages", text: words
        assert_selector ".chat__status[data-status='error']", text: "Your assistant has used this month’s free early access and is paused until the 1st."
        assert_no_selector ".ui-typing"
      end
    end
    assert_not_requested submissions
  end

  # A finished turn's reply is a message by now, only not yet pulled: blanking the words already on the page until
  # then would make them blink out and back. The dots go; the words stay for their message to replace (#clear_live).
  test "the reply streamed so far stays when the turn ends before its message can be pulled" do
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/[^/]+/entries}).to_return(status: 503)
    visit conversation_path(@conversation)
    @conversation.receive_frame(seq: 1, busy: true, tail: "Half a reply", failure: nil)
    assert_text "Half a reply"

    @conversation.receive_frame(seq: 2, busy: false, tail: "", failure: nil)
    assert_selector ".chat__status[data-status='idle']", visible: :all
    assert_text "Half a reply"
  end
end
