require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"

# Slack in a self-serve workspace (McpServer::SelfServe): connected only with
# the install's Slack app; every message asks its owner first, even one she
# asked for, until she answers Always; and each conversation it writes to for
# the first time counts against the workspace's daily limit on new recipients.
class SlackSelfServeTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include EmailTestHelper

  API = "https://slack.com/api".freeze
  APP = { client_id: "slack-client", client_secret: "slack-secret" }.freeze

  setup do
    install_sidecar_settings
    install_email_settings
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/\d+/submissions}).to_return(status: 202, body: { id: 1, status: "placed" }.to_json)
    # For a card's names and what an allowed call goes on to do; a test's own stub answers instead.
    stub_request(:post, %r{\A#{API}/}).to_return(body: { ok: true }.to_json)
    @apps = Rails.application.config.x.connectors[:apps]
    slack_app APP
    sign_in_via_ajent
    @owner = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @workspace = @owner.personal_workspace
    @workspace.update!(self_serve: true)
    @agent = @workspace.agents.sole
    @conversation = create_conversation(@agent)
  end

  teardown do
    Rails.application.config.x.connectors[:apps] = @apps
    remove_email_settings
    remove_sidecar_settings
  end

  test "her Connections offer Slack beside Google only where the install has its whole Slack app, and never an app of her own" do
    get workspace_connectors_path(@workspace)
    assert_select "#gallery_slack_web .ui-row__detail", text: "Finds, reads and sends your Slack messages, direct messages included."
    assert_select "#gallery_slack_web input[name='connector[client_id]']", 0
    assert_select "#gallery_slack", 0
    assert_select "p", text: /\ALet her use your Google and Slack accounts\./
    assert_select "p.ui-group__help", text: "Connect takes you to Google or Slack to sign in, then back here."
    assert_includes Tool::LinkToConnect.services(Workspace.find(@workspace.id)), "slack_web"

    refuse_to_add gallery: "slack_web", name: "own", client_id: "own-id", client_secret: "own-secret"
    refuse_to_add gallery: "slack", name: "older"
    [ {}, APP.except(:client_secret) ].each do |app|
      slack_app app
      get workspace_connectors_path(@workspace)
      assert_select "#gallery_slack_web", 0
      assert_no_match(/Slack/, css_select("main").text)
      refuse_to_add gallery: "slack_web", name: "slack_web"
      assert_not_includes Tool::LinkToConnect.services(Workspace.find(@workspace.id)), "slack_web"
    end
  end

  test "her assistant gets the Slack tools named for it, and no other the connection may list later" do
    connect_slack
    named = %w[ search_messages read_conversation list_conversations open_conversation get_user send_message schedule_message ]
    assert_equal named.sort, McpServer::SelfServe::TOOLS[:slack].sort
    assert_equal named.sort, @connector.listing.pluck("name").sort
    assert_raises(Tool::Refusal) { @connector.call_tool("delete_message", {}) }
  end

  test "a message asks her first though she asked for it, whatever the install allows, until she says Always; reading doesn't ask" do
    connect_slack
    @conversation.submit("Tell the office I'm late", request_id: "app-1", author: @owner, typed: true)
    [ nil, "allow", "everything" ].each do |policy|
      with_setting(:app, :approvals, policy) do
        message = send_message("ask-#{policy}", "C0123ABC4")
        assert message.tool_class.new(message).owners_ask?, "her own words started the run"
        assert message.awaiting_person?, "asks with the install set to #{policy.inspect}: #{message.state} #{message.error}"
        assert_equal %w[ agent ], message.always_choices
      end
    end
    assert_unasked receive("get_user", { "user" => "U0123ABC4" }, "read")

    message = send_message("ask-always", "C0123ABC4")
    post conversation_invocation_approval_path(@conversation, message), params: { decision: "approve", always: "agent" }
    assert_unasked send_message("after-always", "C0123ABC4")

    get agent_permissions_path(@agent)
    assert_select "#permissions .ui-row__label", text: /\ASend Slack messages to anyone/
    delete agent_permission_path(@agent, @agent.permissions.sole)
    assert send_message("after-undo", "C0123ABC4").awaiting_person?
  end

  # An Always on her card is for Slack alone and for that assistant alone, and she can take it back.
  test "an Always for Slack messages covers no other kind of send and no other assistant, and taking it back in settings asks again" do
    @owner.update!(username: "owner")
    connect_slack
    other = create_conversation(@owner.start_agent("Rowan"), durable_id: "13")
    make_core(other.agent, @connector)
    email = { "to" => [ "robin@example.com" ], "subject" => "Friday", "body" => "Two nights." }

    post conversation_invocation_approval_path(@conversation, send_message("s1", "C0123ABC4")), params: { decision: "approve", always: "agent" }
    assert_equal [ [ @agent.id, "mcp__slack_web__send_message", "" ] ],
      Permission.where(agent: @workspace.agents).pluck(:agent_id, :tool_name, :recipient)
    assert_unasked send_message("s2", "C0123ABC4")
    assert_unasked send_message("s3", "D0456DEF7"), "in another conversation too"

    assert receive("send_email", email, "e1", tool: "send_email").awaiting_person?, "her email still asks"
    assert receive("schedule_message", { "channel" => "C0123ABC4", "text" => "Hi", "post_at" => "2026-12-24T09:00:00-05:00" }, "s4").awaiting_person?,
      "a scheduled message is its own Always"
    assert send_message("r1", "C0123ABC4", on: other).awaiting_person?, "another assistant on the same Slack still asks"
    # At their own address, as her username gives them one: the old one only sends her there.
    get agent_section_path(other.agent, :permissions)
    assert_response :success
    assert_select "#permissions .ui-row", 0

    get agent_section_path(@agent, :permissions)
    assert_select "#permissions .ui-row", 1
    assert_select "#permissions form[action=?] button", agent_permission_path(@agent, @agent.permissions.sole), text: "Ask me first"
    delete agent_permission_path(@agent, @agent.permissions.sole)
    assert send_message("s5", "C0123ABC4").awaiting_person?
  end

  test "her card says it is a Slack message, not a tool or a connector" do
    connect_slack
    assert_equal "Send this Slack message?", send_message("s1", "C0123ABC4").approval_title
    later = receive("schedule_message", { "channel" => "C0123ABC4", "text" => "Hi", "post_at" => "2026-12-24T09:00:00-05:00" }, "s2")
    assert_equal "Schedule this Slack message?", later.approval_title
  end

  test "each new conversation counts against the daily limit, before anything is sent; one she has written to does not" do
    connect_slack
    posted = []
    stub_request(:post, "#{API}/chat.postMessage").to_return { |request| posted << form(request)["channel"]; { body: { ok: true, channel: "C1", ts: "1.0" }.to_json } }
    stub_request(:post, "#{API}/chat.scheduleMessage").to_return { |request| posted << form(request)["channel"]; { body: { ok: true, channel: "C1", post_at: 1 }.to_json } }

    with_setting(:app, :self_serve_daily_new_recipients, 2) do
      say "C1"
      say "C1"
      say "D2", tool: "schedule_message", post_at: "2026-12-24T09:00:00-05:00"
      [ [ "D3", "send_message", {} ], [ "D3", "schedule_message", { post_at: "2026-12-24T09:00:00-05:00" } ] ].each do |channel, tool, more|
        refused = assert_raises(Tool::Refusal) { say(channel, tool: tool, **more) }
        assert_equal Workspace::OutboundContact::LIMIT_REACHED, refused.message
      end
      say "D2"
      assert_equal %w[ C1 C1 D2 D2 ], posted

      @workspace.update!(self_serve: false)
      say "D3"
      assert_equal "D3", posted.last, "an ordinary workspace has no such limit"
    end
  end

  test "a message with a time Slack can't take uses none of the limit" do
    connect_slack
    result = @connector.call_tool("schedule_message", { "channel" => "C1", "text" => "Hi", "post_at" => "Friday" })
    assert result["isError"]
    assert_empty @workspace.outbound_contacts
  end

  private
    def slack_app(app) = Rails.application.config.x.connectors[:apps] = { slack: app }

    def connect_slack
      @connector = @workspace.mcp_servers.create!(name: "slack_web", user: @owner, **McpServer.gallery_attributes(:slack_web),
        oauth_tokens: { "access_token" => "xoxp-1", "refresh_token" => "xoxe-1", "expires_at" => 1.hour.from_now.to_i, "team_id" => "T1" })
      make_core(@agent, @connector)
    end

    def refuse_to_add(**fields)
      assert_no_difference -> { @workspace.mcp_servers.count } do
        post connectors_path(workspace_id: @workspace.id), params: { connector: fields }
      end
      assert_match(/isn't available|not available/, flash[:alert])
    end

    def send_message(call_id, channel, on: @conversation)
      receive("send_message", { "channel" => channel, "text" => "Running late" }, call_id, on: on)
    end

    def receive(name, arguments, call_id, on: @conversation, tool: "mcp__slack_web__#{name}")
      payload = invocation_payload(on.reload, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(on, task_id: payload[:taskId], call_id: call_id, tool: tool, arguments: arguments, digest: payload[:digest])
      on.invocations.find_by!(call_id: call_id)
    end

    # Not merely "not waiting": a call that failed isn't waiting either.
    def assert_unasked(call, why = nil) = assert(call.running? || call.succeeded?, "#{why} #{call.tool_name}: #{call.state} #{call.error}")

    def say(channel, tool: "send_message", **more)
      result = @connector.reload.call_tool(tool, { "channel" => channel, "text" => "Hi", **more.stringify_keys })
      assert_nil result["isError"], result.dig("content", 0, "text")
    end

    def form(request) = URI.decode_www_form(request.body).to_h
end
