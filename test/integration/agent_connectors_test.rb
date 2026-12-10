require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# An assistant looks after her own connectors and computer:
# she sends her owner a signed link that opens on one Connect button, or on
# her computer's settings, and she disconnects a connector only once the owner
# says yes, every time.
class AgentConnectorsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include ActiveJob::TestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @person = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @agent = @person.agents.sole
    @conversation = create_conversation(@agent)
  end
  teardown do
    travel_back
    remove_sidecar_settings
  end

  test "she gets a signed link that opens, for her owner, on one Connect Gmail button that comes back to her thread" do
    with_google_app do
      link = invoke("link_to_connect", { "service" => "gmail" }).fetch("result").fetch("link")
      assert_match %r{\Ahttp://localhost/connect/gmail/[^/]+\z}, link

      get URI(link).path
      assert_response :ok
      assert_select "form[action=?][data-turbo=false]", connectors_path(workspace_id: @agent.workspace_id) do
        assert_select "input[name='connector[name]'][value=gmail]"
        assert_select "input[name='connector[gallery]'][value=gmail]"
        assert_select "input[name=return_to_conversation_id][value=?]", @conversation.id.to_s
        assert_select "button", "Connect Gmail"
      end
    end
  end

  test "the link opens for that service only, for her owner only, and lapses" do
    with_google_app do
      path = URI(invoke("link_to_connect", { "service" => "gmail" }).dig("result", "link")).path

      get path.sub("/gmail/", "/calendar/")
      assert_response :not_found, "signed for Gmail only"

      travel Tool::LinkToConnect::LASTS + 1.minute
      get path
      assert_response :not_found
      assert_select "p", /Ask your assistant for a new one/
      travel_back

      bob = create_user(name: "Bob")
      @agent.workspace.memberships.create!(user: bob, role: "member")
      sign_in_via_ajent(subject: "sub-bob", email: "bob@example.com", name: "Bob")
      get path
      assert_response :not_found, "a member who isn't her owner"
    end
  end

  # A link texted to a phone must fit one SMS whole with words around it, as a screen link does (Tool::ScreenLink).
  test "on a short host the link is at most 70 characters, even for an agent numbered in the millions, and opens for her owner" do
    with_google_app do
      with_setting(:app, :url, "https://x.test") do
        link = invoke("link_to_connect", { "service" => "gmail" }).dig("result", "link")
        assert_operator link.length, :<=, 70, link
        large = Agent.new(id: 99_999_999, workspace: @agent.workspace)
        large_link = Tool::LinkToConnect.new(Struct.new(:conversation, :agent, :user, :call_arguments)
          .new(@conversation, large, @person, { "service" => "calendar" })).call(service: "calendar").fetch(:link)
        assert_operator large_link.length, :<=, 70, large_link
        get URI(link).path
        assert_response :ok
        assert_select "button", "Connect Gmail"
      end
    end
  end

  # Links sent before they were short: still hers to open while they last, for one deploy.
  test "a link sent as her signed id still opens for her owner until it lapses" do
    with_google_app do
      path = connect_link_path("gmail", @agent.signed_id(purpose: "connect_gmail", expires_in: Tool::LinkToConnect::LASTS))
      get path
      assert_response :ok
      assert_select "button", "Connect Gmail"
      travel Tool::LinkToConnect::LASTS + 1.minute
      get path
      assert_response :not_found
    end
  end

  test "a service the install can't connect, or one already connected, gets no link" do
    with_setting(:connectors, :apps, {}) do
      assert invoke("link_to_connect", { "service" => "gmail" }, call_id: "toolu_1")["isError"], "no Google app here"
    end
    assert invoke("link_to_connect", { "service" => "dropbox" }, call_id: "toolu_2")["isError"], "not in the gallery"

    @agent.workspace.mcp_servers.create!(user: @person, name: "notion", url: "https://mcp.notion.com/mcp",
      oauth_tokens: { "access_token" => "synthetic", "signed_in_at" => Time.current.to_i })
    refused = invoke("link_to_connect", { "service" => "notion" }, call_id: "toolu_3")
    assert refused["isError"]
    assert_match "already connected", refused.to_json
  end

  test "a computer link opens her computer's settings, except on a self-serve install" do
    link = invoke("link_to_connect", { "service" => "computer" }, call_id: "toolu_1").dig("result", "link")
    get URI(link).path
    assert_redirected_to agent_computer_path(@agent)

    @agent.workspace.update!(self_serve: true)
    assert invoke("link_to_connect", { "service" => "computer" }, call_id: "toolu_2")["isError"]
  end

  test "disconnecting asks her owner every time, even where everything is approved, and only then signs the connector out" do
    notion = @agent.workspace.mcp_servers.create!(user: @person, name: "notion", url: "https://mcp.notion.com/mcp",
      oauth_tokens: { "access_token" => "synthetic", "signed_in_at" => Time.current.to_i })

    with_setting(:app, :approve_everything, true) do
      with_setting(:app, :approvals, "allow") do
        assert_equal "waiting", invoke("disconnect_connector", { "name" => "notion" })["status"]
      end
    end
    card = @conversation.invocations.sole
    assert card.awaiting_person?
    assert_empty card.always_choices, "never Always"
    assert notion.reload.signed_in?, "nothing changes before the owner answers"

    card.approve!(by: @person)
    perform_enqueued_jobs(only: InvocationCallJob)
    assert_equal({ "disconnected" => "notion" }, invoke("disconnect_connector", { "name" => "notion" })["result"])
    assert_not notion.reload.signed_in?
  end

  test "she can't disconnect a connector she doesn't have, or one without a sign-in" do
    @agent.workspace.mcp_servers.create!(user: @person, name: "keyed", url: "https://keyed.example.com/mcp", token: "synthetic-key")

    assert invoke("disconnect_connector", { "name" => "nothing" }, call_id: "toolu_1")["isError"]
    assert invoke("disconnect_connector", { "name" => "keyed" }, call_id: "toolu_2")["isError"]
  end

  test "both are hers to look up, never declared, so no message carries them" do
    names = @agent.own_tools.map(&:tool_name)
    assert_includes names, "link_to_connect"
    assert_includes names, "disconnect_connector"
    assert_not @conversation.declares?("link_to_connect")
    assert_not @conversation.declares?("disconnect_connector")
  end

  private
    def invoke(tool, arguments, call_id: "toolu_1")
      post "/agent/invocations", params: invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id),
        headers: rails_bearer, as: :json
      response.parsed_body
    end

    def with_google_app(&)
      with_setting(:connectors, :apps, { google: { client_id: "instance-id", client_secret: "instance-secret" } }, &)
    end
end
