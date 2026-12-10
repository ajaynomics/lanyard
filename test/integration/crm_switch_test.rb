require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/mcp_test_helper"

# The office's CRM is on unless the install switches it off (APP__CRM). Off,
# it is no office connector at all: not on the Connectors page or the
# workspace's, its pages are not found, and no agent has its tools, even
# where a workspace turned it on before. The wiki is unaffected.
class CrmSwitchTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include McpTestHelper
  include ActiveJob::TestHelper

  WIKI = "http://example-wiki:3000/mcp".freeze
  CRM = "http://example-crm:3000/mcp".freeze
  OWN_CRM = "https://crm.olive.example.com/mcp".freeze

  setup do
    @previous = Rails.application.config.x.install_connectors
    Rails.application.config.x.install_connectors = {
      wiki: { url: WIKI, api_key: "install-wiki-key", tools: %w[ search ] },
      crm: { url: CRM, api_key: "install-crm-key", loaded: false, tools: %w[ find_{one,many}_* ] }
    }
    stub_mcp_server(url: OWN_CRM, tools: [ mcp_tool("find_one_person") ])
    @owner = create_user(name: "Olive")
    @personal = @owner.personal_workspace
    @agent = @owner.agents.sole
    # A workspace of her own lets her in (the test install serves nobody: ACCESS__OWNER_EMAIL).
    Workspace.make(name: "Household", owner: @owner)
    sign_in_via_ajent(subject: "sub-olive", email: "olive@example.com", name: "Olive")
  end
  teardown { Rails.application.config.x.install_connectors = @previous }

  test "on, as by default, the CRM is an office connector on both pages and its tools reach the agents" do
    turn_on_crm

    get connectors_path
    assert_select "#office_connector_wiki"
    get workspace_path(@personal)
    assert_select "#install_connector_crm"
    assert_select "#install_connector_wiki"
    get edit_workspace_install_connector_path(@personal, "crm")
    assert_response :success
    assert_includes tool_names, "find_one_person"
  end

  test "off, the CRM shows nowhere, its pages are not found, and no agent has its tools" do
    turn_on_crm

    with_setting(:app, :crm, false) do
      assert_equal %w[ wiki ], McpServer.install_entries.keys

      get connectors_path
      assert_select "#office_connector_crm", count: 0
      assert_select "#office_connector_wiki"
      get workspace_path(@personal)
      assert_select "#install_connector_crm", count: 0
      assert_select "#install_connector_wiki"

      get edit_workspace_install_connector_path(@personal, "crm")
      assert_response :not_found
      patch workspace_install_connector_path(@personal, "crm"), params: { install_connector: { api_key: "another" } }
      assert_response :not_found
      post office_connectors_path, params: { name: "crm" }
      assert_response :not_found

      assert_not_includes tool_names, "find_one_person"
    end
  end

  # Switching it off only hides it: the sweep keeps each workspace's CRM, and
  # switched back on it is offered and used again with nothing to turn on.
  test "off, the sweep keeps the CRM a workspace turned on, and switched back on it works again" do
    turn_on_crm
    crm = @personal.mcp_servers.find_by!(install: "crm")

    with_setting(:app, :crm, false) do
      InstallConnectorsJob.perform_now

      assert McpServer.exists?(crm.id), "switched off, the workspace's CRM is kept"
      assert @personal.install_connectors.exists?(name: "crm")
      assert_not_includes tool_names, "find_one_person"
    end

    InstallConnectorsJob.perform_now

    assert crm.reload.enabled?
    get workspace_path(@personal)
    assert_select "#install_connector_crm"
    assert_includes tool_names, "find_one_person"
  end

  private
    # Olive's workspace gives the CRM its own key and turns it on, listing its tools.
    def turn_on_crm
      @personal.install_connectors.create!(name: "crm", url: OWN_CRM, api_key: "olive-crm-key")
      perform_enqueued_jobs { assert McpServer.turn_on(@personal, "crm").persisted? }
    end

    def tool_names
      conversation = create_conversation(@agent.reload)
      conversation.toolset.flatten.map { it.try(:original_name) || it.tool_name }.map { it.to_s.split("__").last }
    end
end
