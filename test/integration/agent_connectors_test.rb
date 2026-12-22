require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"

# An assistant looks after her own connectors and computer:
# she sends her owner a signed link that opens on one Connect button, or on
# her computer's settings, and she disconnects a connector only once the owner
# says yes, every time.
class AgentConnectorsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, EmailTestHelper
  include ActiveJob::TestHelper

  setup do
    # Her links go to her owner by email here (Tool::LinkToConnect).
    install_email_settings
    install_sidecar_settings
    sign_in_via_ajent
    @person = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @agent = @person.agents.sole
    @conversation = create_conversation(@agent)
  end
  teardown do
    remove_email_settings
    travel_back
    remove_sidecar_settings
  end

  test "she gets a signed link that opens, for her owner, on one Connect Notion button that comes back to her thread" do
    with_google_app do
      assert invoke("link_to_connect", { "service" => "notion" }).fetch("result").fetch("sent")
      link = Tool::LinkToConnect.link(@agent, "notion")
      assert_match %r{\Ahttp://localhost/connect/notion/[^/]+\z}, link

      get URI(link).path
      assert_response :ok
      assert_select "form[action=?][data-turbo=false]", connectors_path(workspace_id: @agent.workspace_id) do
        assert_select "input[name='connector[name]'][value=notion]"
        assert_select "input[name='connector[gallery]'][value=notion]"
        assert_select "input[name=return_to_conversation_id][value=?]", @conversation.id.to_s
        assert_select "button", "Connect Notion"
      end
    end
  end

  test "the link opens for that service only, for her owner only, and lapses" do
    with_google_app do
      path = URI(Tool::LinkToConnect.link(@agent, "notion")).path

      get path.sub("/notion/", "/calendar/")
      assert_response :not_found, "signed for Notion only"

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
        link = Tool::LinkToConnect.link(@agent, "notion")
        assert_operator link.length, :<=, 70, link
        large = Agent.new(id: 99_999_999, workspace: @agent.workspace)
        large_link = Tool::LinkToConnect.link(large, "calendar")
        assert_operator large_link.length, :<=, 70, large_link
        get URI(link).path
        assert_response :ok
        assert_select "button", "Connect Notion"
      end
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

  {
    gmail: [ "https://www.googleapis.com/auth/gmail.readonly https://www.googleapis.com/auth/gmail.compose", "https://www.googleapis.com/auth/gmail.modify" ],
    drive: [ "https://www.googleapis.com/auth/drive.file", "https://www.googleapis.com/auth/drive" ]
  }.each do |service, (old, now)|
    test "a #{service} signed in before the gallery asked for #{now} gets a link, and its Connect signs that same connector in again" do
      with_google_app do
        connector = @agent.workspace.mcp_servers.create!(user: @person, name: service, **McpServer.gallery_attributes(service), oauth_scope: old,
          oauth_tokens: { "access_token" => "synthetic", "scope" => old, "signed_in_at" => Time.current.to_i })
        assert connector.signed_in?

        assert invoke("link_to_connect", { "service" => service.to_s }).dig("result", "sent")
        host! "localhost"
        path = URI(Tool::LinkToConnect.link(@agent, service.to_s)).path
        with_setting(:access, :emails, [ @person.email ]) do
          get path
          assert_response :ok
          post path, headers: { "Sec-Fetch-Site" => "same-origin" }
        end
        assert_response :see_other
        assert_includes URI.decode_www_form(URI(response.location).query).to_h.fetch("scope").split, now, "her link asks Google for the gallery's value"
        assert connector.reload.resumable_by?(@person), "Connect carries on with this connector rather than adding another"
        host! "www.example.com"

        connector.update!(oauth_tokens: connector.oauth_tokens.merge("scope" => now))
        assert_match "already connected", invoke("link_to_connect", { "service" => service.to_s }, call_id: "toolu_2").to_json
      end
    end
  end

  test "a computer link opens her computer's settings, except on a self-serve install" do
    assert invoke("link_to_connect", { "service" => "computer" }, call_id: "toolu_1").dig("result", "sent")
    link = Tool::LinkToConnect.link(@agent, "computer")
    get URI(link).path
    assert_redirected_to agent_computer_path(@agent)

    @agent.workspace.update!(self_serve: true)
    assert invoke("link_to_connect", { "service" => "computer" }, call_id: "toolu_2")["isError"]
  end

  test "disconnecting asks every time, even where the install allows everything, and only then signs the connector out" do
    notion = @agent.workspace.mcp_servers.create!(user: @person, name: "notion", url: "https://mcp.notion.com/mcp",
      oauth_tokens: { "access_token" => "synthetic", "signed_in_at" => Time.current.to_i })

    with_setting(:app, :approvals, "allow") do
      assert_equal "waiting", invoke("disconnect_connector", { "name" => "notion" })["status"]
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
    assert_not_includes @conversation.tools.map(&:tool_name), "link_to_connect"
    assert_not_includes @conversation.tools.map(&:tool_name), "disconnect_connector"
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
