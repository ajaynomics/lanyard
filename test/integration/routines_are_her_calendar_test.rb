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

  test "the page of routine rows is still there" do
    get "/agents/#{@agent.id}/routines"
    assert_response :success
  end
end
