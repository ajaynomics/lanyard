require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

class McpServer::GoogleChatTest < ActiveSupport::TestCase
  include AgentTestHelper

  CHAT = "https://chat.googleapis.com/v1".freeze
  G = "https://www.googleapis.com/auth/".freeze
  SCOPES = %w[ chat.spaces.readonly chat.messages.readonly chat.messages.create chat.messages.reactions.create ].map { "#{G}#{it}" }.join(" ").freeze

  setup do
    @agent = create_user(name: "Chat Owner", email: "chat.owner@example.test").agents.sole
    @invocation = Invocation.new(conversation: create_conversation(@agent))
  end

  test "gallery Chat uses own OAuth app or vault, refuses install Google app and self-serve" do
    entry = DurableAssistants.config(:connectors, :gallery, :chat)
    assert_equal [ nil, true, true, "oauth2.googleapis.com", SCOPES ], entry.values_at(:app, :own_client, :vault, :vault_host, :scope)

    pasted = chat_connector
    assert_equal [ :chat, false, "ok" ], [ pasted.google, pasted.unavailable_chat?, pasted.status ]

    ws, u, attrs = @agent.workspace, @agent.user, McpServer.gallery_attributes(:chat)
    vaulted = u.mcp_servers.create!(name: "chat_v", **attrs, vault_entry: "Chat app", refreshed_at: Time.current, oauth_tokens: tok)
    assert_equal [ true, false, "ok" ], [ vaulted.vault_app?, vaulted.unavailable_chat?, vaulted.status ]

    # From the gallery with the vault entry left blank: asked for the entry, not told Chat is unavailable.
    bare = McpServer.new(workspace: ws, user: u, name: "bare", **attrs)
    assert_not bare.valid?
    assert_equal [ true, false ], [ bare.errors.of_kind?(:vault_entry, :blank), bare.errors[:base].include?(McpServer::CHAT_UNAVAILABLE) ]
    inst = McpServer.new(workspace: ws, user: u, name: "inst", **attrs, oauth_app: "google", client_id: "c")
    assert_not inst.valid?
    assert_includes inst.errors[:base], McpServer::CHAT_UNAVAILABLE
    inst_vault = McpServer.new(workspace: ws, user: u, name: "inst_v", **attrs, oauth_app: "google", vault_entry: "Chat app")
    assert_not inst_vault.valid?
    assert_includes inst_vault.errors[:base], McpServer::CHAT_UNAVAILABLE

    ws.update!(self_serve: true)
    assert_not McpServer.new(workspace: ws, user: u, name: "ss", **attrs, client_id: "c", client_secret: "s").valid?
  end

  test "install-app Chat with pasted client stays unavailable" do
    c = legacy_chat("inst_c", oauth_app: "google", client_id: "c").reload
    assert_equal [ true, false, false, "unavailable" ], [ c.unavailable_chat?, c.own_chat_client?, c.vault_app?, c.status ]
  end

  test "install-app Chat without pasted client is not vault_app" do
    c = legacy_chat("inst_v", oauth_app: "google")
    assert_equal [ true, false, "unavailable" ], [ c.unavailable_chat?, c.vault_app?, c.status ]
  end

  test "unavailable Chat updates and removes without vault_entry" do
    [ legacy_chat("old_g", oauth_app: "google"), legacy_chat("old_gc", oauth_app: "google", client_id: "c"),
      legacy_chat("old_b") ].each do |c|
      assert c.update(enabled: false), c.errors.full_messages.join(", ")
      c.destroy!
    end
  end

  test "reads run at once, writes ask every time without Always, read-only hides writes" do
    chat = chat_connector
    assert_equal %w[ list_spaces list_messages get_message send_message react ], McpServer::Google.listing(:chat).pluck("name")
    %w[ list_spaces list_messages get_message ].each { assert_nil @agent.conversation.tool("mcp__chat__#{it}").asks }

    with_setting(:app, :approvals, "everything") do
      { "send_message" => { "space" => "spaces/A", "text" => "Hi." }, "react" => { "message" => "spaces/A/messages/m1", "emoji" => "👍" } }.each do |n, args|
        inv = receive("mcp__chat__#{n}", args, "chat-#{n}")
        assert inv.awaiting_person? && inv.always_choices.empty?, n
      end
    end

    chat.update!(oauth_scope: "#{G}chat.spaces.readonly #{G}chat.messages.readonly")
    names = @agent.reload.conversation.tools.map(&:tool_name)
    assert_includes names, "mcp__chat__list_messages"
    assert_empty names & %w[ mcp__chat__send_message mcp__chat__react ]
  end

  test "spaces, messages, posting and reactions run against synthetic stubs" do
    chat_connector
    s = "spaces/A"
    stub_request(:get, "#{CHAT}/spaces").with(query: { pageSize: "100", filter: 'spaceType = "SPACE"' })
      .to_return(json(spaces: [ { name: s, displayName: "Launch", spaceType: "SPACE" } ]))
    stub_request(:get, "#{CHAT}/#{s}/messages").with(query: { pageSize: "25", orderBy: "createTime desc", filter: 'createTime > "2026-11-09T00:00:00Z"' })
      .to_return(json(messages: [ { name: "#{s}/messages/m1", sender: { name: "users/1", displayName: "Robin" }, text: "Hi?" } ]))
    stub_request(:get, "#{CHAT}/#{s}/messages/m1").to_return(json(name: "#{s}/messages/m1", text: "Hi?"))
    posted = stub_request(:post, "#{CHAT}/#{s}/messages").with(query: { messageReplyOption: "REPLY_MESSAGE_FALLBACK_TO_NEW_THREAD" },
      body: { text: "Go.", thread: { name: "#{s}/threads/t1" } }.to_json).to_return(json(name: "#{s}/messages/m9"))
    reacted = stub_request(:post, "#{CHAT}/#{s}/messages/m9/reactions").with(body: { emoji: { unicode: "👍" } }.to_json)
      .to_return(json(name: "#{s}/messages/m9/reactions/r1", emoji: { unicode: "👍" }))

    assert_equal [ s ], call("list_spaces", type: "SPACE")["spaces"].pluck("space")
    assert_equal "Robin", call("list_messages", space: s, after: "2026-11-09T00:00:00Z")["messages"].first["sender"]
    assert_equal "Hi?", call("get_message", message: "#{s}/messages/m1")["text"]
    assert_equal "#{s}/messages/m9", call("send_message", space: s, text: "Go.", thread: "#{s}/threads/t1")["message"]
    assert_equal "👍", call("react", message: "#{s}/messages/m9", emoji: "👍")["emoji"]
    assert_requested posted
    assert_requested reacted
  end

  test "fail-first no-send: no live network or Chat POST leaves tests" do
    chat_connector
    with_setting(:app, :approvals, "everything") do
      assert receive("mcp__chat__send_message", { "space" => "spaces/A", "text" => "Hold" }, "no-1").awaiting_person?
    end
    assert_raises(Tool::Refusal) { call("send_message", space: "../users/me", text: "Hi.") }
    assert_raises(Tool::Refusal) { call("react", message: "spaces/A/messages/m1", emoji: "nope") }
    assert_not_requested :post, %r{\Ahttps://chat\.googleapis\.com/}
    assert_raises(WebMock::NetConnectNotAllowedError) { call("send_message", space: "spaces/A", text: "Fail closed") }
  end

  private
    def tok = { "access_token" => "syn", "expires_at" => 1.hour.from_now.to_i, "scope" => SCOPES }

    def chat_connector
      attrs = McpServer.gallery_attributes(:chat)
      @agent.user.mcp_servers.create!(name: "chat", **attrs, client_id: "chat.example.test", client_secret: "syn",
        refreshed_at: Time.current, oauth_tokens: tok).tap { make_core(@agent, it) }
    end

    def legacy_chat(name, **extra)
      McpServer.new(workspace: @agent.workspace, user: @agent.user, name:, **McpServer.gallery_attributes(:chat), **extra).tap { it.save!(validate: false) }
    end

    def call(name, **args) = @agent.reload.conversation.tool("mcp__chat__#{name}").new(@invocation).call(**args)

    def receive(tool, args, id)
      p = invocation_payload(@agent.conversation, tool: tool, arguments: args, call_id: id)
      Invocation.receive(@agent.conversation, task_id: p[:taskId], call_id: id, tool: tool, arguments: args, digest: p[:digest])
      @agent.conversation.invocations.find_by!(call_id: id)
    end

    def json(body) = { status: 200, headers: { "Content-Type" => "application/json" }, body: body.to_json }
end
