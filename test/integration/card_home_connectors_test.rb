require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Her card on home shows her connectors as chips: each the workspace has, connected
# or not, to its own page; Gmail and Google Calendar until it has them, and the
# office's wiki and CRM until it turns them on, each to Connectors. A self-serve
# workspace has no office connectors, so its card offers none.
class CardHomeConnectorsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    install_sidecar_settings
    @previous = Rails.application.config.x.install_connectors
    Rails.application.config.x.install_connectors = {
      wiki: { url: "http://example-wiki:3000/mcp", api_key: "install-wiki-key", tools: %w[ search ] },
      crm: { url: "http://example-crm:3000/mcp", api_key: "install-crm-key", tools: %w[ search ] }
    }
  end
  teardown do
    Rails.application.config.x.install_connectors = @previous
    remove_sidecar_settings
  end

  test "her card has a chip for each connector, connected or not, each to where it is managed or connected" do
    with_google do
      sign_in_via_ajent
      gmail = workspace.mcp_servers.create!(user: person, name: "gmail", url: "https://gmailmcp.googleapis.com/mcp/v1")
      gmail.update_columns(oauth_tokens: { "access_token" => "made-up" }, refreshed_at: Time.current)
      notion = workspace.mcp_servers.create!(user: person, name: "notion", url: "https://mcp.notion.com/mcp")
      notion.update_columns(refreshed_at: Time.current, refresh_error: "It stopped answering.")

      get root_path

      assert_select "##{dom_id(starter, :home)} .home-card__chips" do
        assert_select "a[href=?][data-connected=true]", connector_path(gmail), text: "Gmail connected"
        assert_select "a[href=?][data-connected=false]", connector_path(notion), text: "Notion not connected"
        assert_select "a[href=?][data-connected=false]", workspace_connectors_path(workspace), text: "Google Calendar not connected"
        assert_select "a[href=?][data-connected=false]", workspace_connectors_path(workspace), text: "wiki not connected"
        assert_select "a[href=?][data-connected=false]", workspace_connectors_path(workspace), text: "crm not connected"
        assert_select "a", text: /\AGmail not connected/, count: 0
      end
    end
  end

  test "in a self-serve workspace, her card has no chip for the office's wiki or CRM" do
    with_google do
      sign_in_via_ajent
      workspace.update!(self_serve: true)

      get root_path

      assert_select "##{dom_id(starter, :home)} .home-card__chips" do
        assert_select "a", text: "Gmail not connected"
        assert_select "a", text: /wiki|crm/, count: 0
      end
    end
  end

  # She pressed Connect Gmail in setup and left Google's page. Her link makes a Gmail on her
  # thread, off until she signs in (Agent::GmailConnect), which the card doesn't list; it took Gmail off the offer too, so
  # the chip went. Unfinished, it still says Gmail not connected, to where she connects it; once signed in, it doesn't.
  test "in a self-serve workspace, a Gmail on her thread she never finished signing in to still shows Gmail not connected" do
    with_google do
      sign_in_via_ajent
      workspace.update!(self_serve: true)
      unfinished = starter.conversation.mcp_servers.create!(**McpServer.gallery_attributes(:gmail), user: person, name: "gmail", enabled: false)

      get root_path
      assert_select "##{dom_id(starter, :home)} .home-card__chips" do
        assert_select "a[href=?][data-connected=false]", workspace_connectors_path(workspace), text: "Gmail not connected"
      end

      unfinished.update_columns(enabled: true, oauth_tokens: { "access_token" => "made-up" })
      get root_path
      assert_select "##{dom_id(starter, :home)} .home-card__chips a", text: "Gmail not connected", count: 0

      # One for every agent, never signed in, still holds the name: the card lists it, to its own page.
      unfinished.destroy!
      workspace.mcp_servers.create!(**McpServer.gallery_attributes(:gmail), user: person, name: "gmail")
      assert_not_includes Conversation::Opening.new(starter).connect_offer.to_h.keys, :gmail
    end
  end

  private
    def person = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the person it signed in

    def starter = person.starter

    def workspace = starter.workspace

    def with_google(&block)
      with_setting(:connectors, :apps, { google: { client_id: "made-up-client.apps.example.test" } }, &block)
    end
end
