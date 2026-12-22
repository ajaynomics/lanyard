require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/fake_oauth_mcp"

# In a real browser: she texts her owner a link, the owner opens
# it, taps Connect once and signs in at the service (FakeOauthMcp, on this
# machine), and lands back on her thread connected. She then asks to
# disconnect it, and it goes only once the owner allows the card.
class AgentConnectorsSystemTest < ApplicationSystemTestCase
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
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(status: 503, body: { error: "not_ready" }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({}))
      .to_return(body: { status: "waiting", failure: nil, pendingInputs: [], queued: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/wakes").to_return(body: { rung: true }.to_json)
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 202, body: { id: 1, status: "queued" }.to_json)
    @service = Capybara::Server.new(FakeOauthMcp.new).boot
    @connectors = Rails.application.config.x.connectors
    Rails.application.config.x.connectors = @connectors.to_h.merge(gallery: { wiki: { label: "Wiki", url: "#{@service.base_url}/mcp", description: "The team's wiki." } })
  end

  teardown do
    remove_email_settings
    Rails.application.config.x.connectors = @connectors
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "her link opens on one Connect button, the owner signs in at the service and lands on the plain connected page" do
    assert_equal "Sent the link to your email", receive("link_to_connect", { "service" => "wiki" }, "toolu_1").dig("result", "sent")
    link = Tool::LinkToConnect.link(@agent, "wiki")

    visit URI(link).path
    assert_selector "h1", text: "Connect Wiki"
    assert_text "#{@agent.name} asked to connect your Wiki."
    click_on "Connect Wiki"

    assert_selector "h1", text: "Connected."
    assert_text "You can close this page."
    assert_no_selector "nav"
    assert @agent.workspace.mcp_servers.find_by!(name: "wiki").signed_in?
  end

  test "she asks to disconnect, nothing changes until the owner allows the card, then the connector is signed out" do
    wiki = @agent.workspace.mcp_servers.create!(user: @person, name: "wiki", url: "#{@service.base_url}/mcp",
      oauth_tokens: { "access_token" => "synthetic", "signed_in_at" => Time.current.to_i })
    assert_equal "waiting", receive("disconnect_connector", { "name" => "wiki" }, "toolu_1")["status"]
    card = @conversation.invocations.sole
    assert wiki.reload.signed_in?

    visit approval_path(card)
    assert_text "Let #{@agent} disconnect wiki?"
    assert_no_button "Always for this agent"
    click_on "Allow once"
    assert_text "Allowed."

    # The sidecar asks again once it is answered, as it does after any card.
    receive("disconnect_connector", { "name" => "wiki" }, "toolu_1")
    perform_enqueued_jobs(only: InvocationCallJob)
    assert_not wiki.reload.signed_in?
  end

  private
    def receive(tool, arguments, call_id)
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation.reload, task_id: payload[:taskId], call_id: call_id, tool: tool, arguments: arguments, digest: payload[:digest]).deep_stringify_keys
    end
end
