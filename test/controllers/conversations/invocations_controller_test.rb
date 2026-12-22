require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/passbolt_test_helper"

# A tool call's card fetched by an open thread when a broadcast says it changed (Invocation#show),
# rendered for the signed-in viewer, never for nobody, and scoped to the viewer's workspace.
class Conversations::InvocationsControllerTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include PassboltTestHelper

  SCREEN_ENTRY = "22222222-2222-4222-8222-222222222222"
  SCREEN_SITE = "https://bank.example/login"
  SCREEN_VAULT_USER = "11111111-1111-4111-8111-111111111111"

  setup do
    install_sidecar_settings
    install_fake_passbolt
    @alice = create_user(name: "Alice", email: "operator@example.com")
    @agent = @alice.agents.sole
    @agent.create_computer!(provider: "sprites", state: "on")
    @workspace = Workspace.make(name: "Team", owner: @alice)
    @member = create_user(name: "Member", email: "member@example.com")
    @workspace.memberships.create!(user: @member, role: "member")
    @agent.update!(workspace: @workspace)
    @conversation = create_conversation(@agent)
  end

  teardown do
    remove_fake_passbolt
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "the card's fetch renders viewer-specific buttons inline for the owner, omits them for others and alias sessions, and refuses nobody" do
    invocation = create_saved_sign_in_card
    path = conversation_invocation_path(@conversation, invocation)

    # Unauthenticated ("nobody"): redirected to sign in, never rendered.
    get path, headers: { "Accept" => "text/vnd.turbo-stream.html" }
    assert_redirected_to sign_in_path

    # Personal sign-in as the agent owner: renders inline Always-allow button, no lazy frame fallback.
    sign_in_as(@alice)
    get path, headers: { "Accept" => "text/vnd.turbo-stream.html" }
    assert_response :ok
    assert_equal "text/vnd.turbo-stream.html", response.media_type
    assert_equal "no-store", response.headers["Cache-Control"]
    assert_select "turbo-stream[action=replace][target=?]:not([method])", invocation.dom_target do
      assert_select "button", text: "Allow once"
      assert_select "button", text: "Always allow #{@agent} to fill Bank on https://bank.example"
      assert_select "turbo-frame[src]", count: 0
    end

    # Same workspace member (not owner): sees Allow once, never owner's saved sign-in grant button.
    sign_in_as(@member, email: @member.email)
    get path, headers: { "Accept" => "text/vnd.turbo-stream.html" }
    assert_response :ok
    assert_select "turbo-stream[action=replace][target=?]", invocation.dom_target do
      assert_select "button", text: "Allow once"
      assert_select "button", text: /Always allow #{@agent} to fill/, count: 0
      assert_select "turbo-frame[src]", count: 0
    end

    # Non-personal (alias) sign-in as @alice with another email: personal_sign_in? is false.
    sign_in_as(@alice)
    signed_in_session.update!(email: "member@example.com")
    get path, headers: { "Accept" => "text/vnd.turbo-stream.html" }
    assert_response :ok
    assert_select "turbo-stream[action=replace][target=?]", invocation.dom_target do
      assert_select "button", text: "Allow once"
      assert_select "button", text: /Always allow #{@agent} to fill/, count: 0
      assert_select "turbo-frame[src]", count: 0
    end
  end

  test "another workspace, wrong conversation, or non-stream requests are refused, and fetching never changes the open workspace" do
    @agent.memory_lines.remember("dentist", "Dr. Lee")
    payload = invocation_payload(@conversation, tool: "forget_note", arguments: { "key" => "dentist" }, call_id: "toolu_note")
    Invocation.receive(@conversation, task_id: 7, call_id: "toolu_note", tool: "forget_note", arguments: payload[:arguments], digest: payload[:digest])
    invocation = @conversation.invocations.find_by!(call_id: "toolu_note")

    robin = create_user(name: "Robin")
    robin_agent = robin.agents.sole
    robin_conversation = create_conversation(robin_agent, durable_id: "99")
    same_agent_other_thread = @agent.conversations.create!(parent: @conversation, root: @conversation, request_id: "branch")

    # Another workspace's user gets 404 for both turbo_stream and plain HTML (before 406), and across mismatched threads.
    sign_in_as(robin)
    [ [ @conversation, invocation ], [ robin_conversation, invocation ] ].each do |conversation, card|
      get conversation_invocation_path(conversation, card), headers: { "Accept" => "text/vnd.turbo-stream.html" }
      assert_response :not_found
      get conversation_invocation_path(conversation, card)
      assert_response :not_found
    end

    sign_in_as(@alice)
    get conversation_invocation_path(same_agent_other_thread, invocation), headers: { "Accept" => "text/vnd.turbo-stream.html" }
    assert_response :not_found

    get conversation_invocation_path(@conversation, invocation)
    assert_response :not_acceptable, "the card's page is its thread"

    # Refetched never changes session[:workspace_id]: keep Alice's personal workspace open while fetching Team's card.
    get conversations_path
    personal_workspace_id = session[:workspace_id]
    assert_not_equal @workspace.id, personal_workspace_id

    get conversation_invocation_path(@conversation, invocation), headers: { "Accept" => "text/vnd.turbo-stream.html" }
    assert_response :ok
    assert_equal personal_workspace_id, session[:workspace_id]
  end

  private
    def sign_in_as(user, email: "operator@example.com") = sign_in_via_ajent(subject: user.oidc_sub, email: email, name: user.name)

    def create_saved_sign_in_card
      Rails.application.config.x.passbolt[:url] = "https://passwords.example"
      metadata = { "id" => SCREEN_ENTRY, "name" => "Bank", "uri" => SCREEN_SITE, "uris" => [ SCREEN_SITE ] }
      install_fake_native_vault do |operation, _id, _answers, include_vault_user: false, **_rest|
        case operation
        when "list" then include_vault_user ? [ metadata.merge("vault_user_id" => SCREEN_VAULT_USER) ] : [ metadata ]
        when "metadata" then include_vault_user ? metadata.merge("vault_user_id" => SCREEN_VAULT_USER) : metadata
        end
      end

      payload = invocation_payload(@conversation, tool: "sign_in_with_saved_password", arguments: { "name" => "Bank" }, call_id: "toolu_ssi")
      post "/agent/invocations", params: payload.merge(screenSignIn: true), headers: rails_bearer, as: :json
      first = response.parsed_body
      target = { "origin" => "https://bank.example", "tab" => "tab", "root" => "root/loader", "frames" => [ "root/loader" ] }
      post "/agent/invocations", params: payload.merge(screenSignIn: true, screenProof: first["challenge"], screenTarget: target,
        screenCheck: first["screenCheck"]), headers: rails_bearer, as: :json
      assert_equal "waiting", response.parsed_body["status"]
      @conversation.invocations.find_by!(call_id: "toolu_ssi")
    end
end
