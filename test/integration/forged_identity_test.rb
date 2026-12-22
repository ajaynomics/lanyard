require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# A Sprite, or the sidecar, can reach kamal-proxy on the host's network and write
# any header it likes. Nothing it writes may make it somebody: the session
# cookie (which only Rails can make) is the only identity, and the sidecar's
# callbacks have their own bearer. Nothing is in front of the app, and no
# header it reads decides who anyone is.
class ForgedIdentityTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  PERSON = "operator@example.com".freeze

  FORGED = {
    "Cf-Access-Authenticated-User-Email" => PERSON, "Cf-Access-Jwt-Assertion" => "eyJhbGciOiJub25lIn0.e30.", # gitleaks:allow
    "Cf-Access-Authenticated-User-Id" => "1", "X-Forwarded-User" => PERSON, "X-Forwarded-Email" => PERSON,
    "X-Forwarded-Preferred-Username" => PERSON, "X-Auth-Request-User" => PERSON, "X-Auth-Request-Email" => PERSON,
    "X-Remote-User" => PERSON, "Remote-User" => PERSON, "Remote-Email" => PERSON, "X-Authenticated-User" => PERSON,
    "X-User" => PERSON, "X-Email" => PERSON, "X-Real-IP" => "127.0.0.1", "X-Forwarded-For" => "127.0.0.1",
    "Forwarded" => "for=127.0.0.1;proto=https", "X-Forwarded-Proto" => "https", "X-Forwarded-Host" => "localhost",
    "Authorization" => "Bearer #{PERSON}", "Origin" => "http://localhost"
  }.freeze

  UPGRADE = { "Upgrade" => "websocket", "Connection" => "Upgrade", "Sec-WebSocket-Version" => "13",
              "Sec-WebSocket-Key" => "dGhlIHNhbXBsZSBub25jZQ==" }.freeze

  setup do
    install_sidecar_settings
    # The person the headers claim to be is real, with an agent and a conversation,
    # so a header that were trusted would find something.
    @person = User.sign_in!(sub: "sub-maya", email: PERSON, name: "Maya")
    @agent = @person.agents.sole
    @agent.create_computer!(provider: "sprites", state: "on")
    @conversation = create_conversation(@agent)
  end
  teardown { remove_sidecar_settings }

  test "identity headers, from the proxy's own network, open no page and start no session" do
    from_a_sprite = { "REMOTE_ADDR" => "192.0.2.2" }
    pages = [ [ :get, root_path ], [ :get, agent_path(@agent) ], [ :get, agent_tools_path(@agent) ], [ :get, settings_path ], [ :get, new_agent_path ],
              [ :get, conversation_path(@conversation) ], [ :get, conversation_export_path(@conversation) ],
              [ :get, conversation_screen_path(@conversation), UPGRADE ], [ :get, connectors_path ], [ :get, subscriptions_path ],
              [ :post, agents_path ], [ :post, conversation_submissions_path(@conversation) ],
              [ :patch, agent_path(@agent) ], [ :delete, sign_out_path ] ]

    pages.each do |verb, path, extra|
      public_send(verb, path, headers: FORGED.merge(extra || {}), env: from_a_sprite)

      assert_redirected_to sign_in_path, "#{verb.upcase} #{path} must not know who the headers claim to be"
      assert_nil signed_in_session, "#{verb.upcase} #{path} started a session"
    end
    assert_equal 1, User.count, "no one was made or found by their headers" # tenancy-ok: proving nobody was created
  end

  test "the sign-in page is all a header-only visitor can see" do
    get sign_in_path, headers: FORGED

    assert_response :success
    assert_select "h1", "Durable Assistants"
    assert_nil signed_in_session
  end

  test "the sidecar's callbacks answer only to their own bearer, whatever else a request claims" do
    forged = FORGED.except("Authorization", "X-Forwarded-For", "X-Forwarded-Host") # those alone are refused as from outside
    %i[ accesses invocations frames syncs sign_ins cards helpers ].each do |resource|
      post public_send("sidecar_#{resource}_path"), headers: forged
      assert_response :unauthorized, "#{resource} with no bearer"

      post public_send("sidecar_#{resource}_path"), headers: forged.merge("Authorization" => "Bearer #{PERSON}")
      assert_response :unauthorized, "#{resource} with a guessed bearer"

      post public_send("sidecar_#{resource}_path"), headers: forged.merge("Authorization" => "Bearer #{SIDECAR_TOKEN}")
      assert_response :unauthorized, "#{resource} with the sidecar's own token, which is not Rails' token"

      post public_send("sidecar_#{resource}_path"), headers: FORGED.merge("Authorization" => "Bearer #{RAILS_TOKEN}")
      assert_response :not_found, "#{resource} from outside the host, even with Rails' token"
    end
  end

  test "the control: the same pages answer a person who really signed in" do
    sign_in_via_ajent(subject: "sub-maya", email: PERSON)

    get agent_path(@agent)
    assert_response :success
    get conversation_path(@conversation)
    assert_response :success
  end

  # A request about one card or thread is let through by the person's being in
  # its workspace (Authentication#find_in_workspace): nothing a request claims,
  # the workspace it names included, stands in for that membership.
  test "a signed-in person's notice answer or message reaches no card or thread in a workspace they are not in" do
    sign_in_via_ajent
    card = @conversation.invocations.create!(task_id: "7", call_id: "c1", tool_name: "forget_note", arguments: { "key" => "k" },
      digest: "d", state: "awaiting_person", expires_at: 1.hour.from_now)
    claims = FORGED.except("Authorization").merge("X-Workspace-Id" => @agent.workspace_id.to_s, "Accept" => "application/json")

    post conversation_invocation_approval_path(@conversation, card), params: { decision: "deny", version: Invocation::Card.new(card).version,
      workspace_id: @agent.workspace_id }, as: :json, headers: claims
    assert_response :not_found
    post conversation_submissions_path(@conversation), params: { content: "Hi", request_id: "forged-1", workspace_id: @agent.workspace_id },
      as: :json, headers: claims
    assert_response :not_found

    assert card.reload.awaiting_person?
  end

  # Active Storage's links are public to whoever holds one, unless its
  # controllers answer to the sign-in. Pictures a conversation's screen showed are
  # private, and nothing else stands in front of them without Access.
  test "a picture's link needs a signed-in person, whatever else a request claims" do
    message = @conversation.messages.create!(entry_key: "1", entry_id: 1, role: "user", content: "Look")
    message.images.attach(io: StringIO.new("not really a png"), filename: "picture.png", content_type: "image/png")
    link = rails_blob_path(message.images.first, disposition: "inline")

    get link, headers: FORGED
    assert_redirected_to sign_in_path
    assert_nil signed_in_session

    sign_in_via_ajent(subject: "sub-maya", email: PERSON)
    get link
    assert_response :redirect
    assert_match %r{/rails/active_storage/disk/}, response.location
    get response.location
    assert_response :success
    assert_equal "not really a png", response.body
  end
end
