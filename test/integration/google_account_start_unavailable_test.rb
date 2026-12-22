require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Slice 2 finding #1: when this install's Google app can't
# be read, every place the owner would start a Google sign-in says so, instead
# of hiding the link or answering "not found" or "expired".
class GoogleAccountStartUnavailableTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  INSTANCE_APP = { google: { client_id: "synthetic-instance-id", client_secret: "synthetic-instance-secret" } }.freeze
  # The approved words, with and without the install's support address.
  SUPPORT = "help@office.example"
  WITH_SUPPORT = "Google sign-in links can’t be made right now. Try again later. If it still fails, write to help@office.example."
  WITHOUT_SUPPORT = "Google sign-in links can’t be made right now. Try again later."

  setup do
    @person = create_user(name: "Unavailable Owner", email: "unavailable-owner@example.test")
    @conversation = @person.agents.sole.conversation
    @connector = @person.personal_workspace.mcp_servers.create!(user: @person, name: "gmail_unavailable", enabled: false,
      url: "https://gmailmcp.googleapis.com/mcp/v1", conversation: @conversation,
      oauth_scope: "https://www.googleapis.com/auth/gmail.modify", oauth_app: "google")
    @path = connector_google_account_start_path(@connector)
  end

  test "the connector card says the Google app can't be read, in place of the link form" do
    sign_in_via_ajent(subject: @person.oidc_sub, email: @person.email, name: @person.name)
    with_setting(:connectors, :apps, INSTANCE_APP) do
      get conversation_connectors_path(@conversation)
      assert_select "form[action='#{@path}'] input[type=submit][value=?]", "Create Google sign-in link"
      assert_select ".flash[data-kind=alert]", text: /Google sign-in links/, count: 0
    end

    with_setting(:connectors, :apps, {}) do
      with_setting(:app, :support_address, SUPPORT) { get conversation_connectors_path(@conversation) }
      assert_select "form[action='#{@path}']", count: 0
      assert_select ".flash[data-kind=alert]", text: WITH_SUPPORT

      with_setting(:app, :support_address, Conversation::AnswerBack::NO_SUPPORT_ADDRESS) { get conversation_connectors_path(@conversation) }
      assert_select ".flash[data-kind=alert]", text: WITHOUT_SUPPORT
    end
  end

  test "creating the link answers 503 with the reason, not a bare 404" do
    sign_in_via_ajent(subject: @person.oidc_sub, email: @person.email, name: @person.name)
    with_setting(:connectors, :apps, {}) do
      with_setting(:app, :support_address, SUPPORT) do
        assert_error_reported(RuntimeError) { post @path, params: { expected_email: "mailbox@example.test" } }
      end
      assert_response :service_unavailable
      assert_equal WITH_SUPPORT, response.body
      assert_equal 0, GoogleAccountStart.count
    end
  end

  test "her one-press connect link answers 503 with the reason, not Link expired" do
    @person.agents.sole.workspace.update!(self_serve: true)
    host! "localhost"
    path = connect_google_link_path(Agent::GmailConnect.token_for(@person.agents.sole.reload))
    with_setting(:connectors, :apps, {}) do
      with_setting(:access, :emails, [ @person.email ]) do
        with_setting(:app, :support_address, Conversation::AnswerBack::NO_SUPPORT_ADDRESS) do
          assert_error_reported(RuntimeError) { post path, headers: { "Sec-Fetch-Site" => "same-origin" } }
        end
      end
    end
    assert_response :service_unavailable
    assert_equal WITHOUT_SUPPORT, response.body
    assert_not_includes response.body, "Link expired"
    assert_equal 0, GoogleAccountStart.count
  end
end
