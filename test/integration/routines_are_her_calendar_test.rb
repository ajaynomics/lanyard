require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/caldav_test_helper"

# GO list row 10: a routine is a repeating item with an alarm on her
# assistant's own calendar, added by add_routine and changed or cancelled
# with the calendar tools. A Routine row kept from before can still be seen
# and stopped, on its page and by list_routines and remove_routine, until
# none is left.
class RoutinesAreHerCalendarIntegrationTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, CaldavTestHelper

  setup do
    install_sidecar_settings
    install_caldav
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the signed-in person
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password")
  end

  teardown do
    remove_caldav
    remove_sidecar_settings
  end

  test "her assistant is offered add_routine and the calendar tools, and still the tools for a Routine row" do
    # Declared in every message, or looked up (Tool::Catalog::CORE).
    tools = @agent.conversation.definition.values_at(:tools, :lookup).flatten.pluck(:name)

    assert_includes tools, "add_routine"
    assert_includes tools, "calendar_delete"
    assert_includes tools, "list_routines"
    assert_includes tools, "remove_routine"
  end

  # Routines are set by task alarms on every agent. A
  # switch kept from before, hers or her workspace's, hides none.
  test "no switch hides add_routine, list_routines or remove_routine, and none is offered" do
    routines = %w[ add_routine list_routines remove_routine ]
    @agent.update_columns(disabled_tools: routines)
    @agent.workspace.update_columns(disabled_tools: routines)

    tools = @agent.reload.conversation.definition.values_at(:tools, :lookup).flatten.compact.pluck(:name)
    routines.each { assert_includes tools, it }
    routines.each { assert @agent.conversation.tool(it).present?, "#{it} callable" }
    @agent.update_columns(disabled_tools: routines + %w[ waiting_messages ])
    assert_not_includes @agent.reload.conversation.definition.values_at(:tools, :lookup).flatten.compact.pluck(:name), "waiting_messages",
      "only routines: a hide on any other tool, one every agent has included, still holds"

    get agent_section_path(@agent, :tools)
    assert_response :success
    routines.each { assert_select "#tool_#{it}", count: 0 }
    assert_select ".ui-row", text: /Add routine.*Always on/m

    get workspace_path(@agent.workspace)
    assert_response :success
    routines.each { assert_select "#workspace_disabled_#{it}", count: 0 }
    patch workspace_tool_switches_path(@agent.workspace, tool: "add_routine", setting: "disabled_tools", on: "1")
    assert_response :not_found
  end

  test "the page of routine rows is still there" do
    get "/agents/#{@agent.id}/routines"
    assert_response :success
  end
end
