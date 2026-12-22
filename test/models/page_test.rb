require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Workspace#page_refusals, one pattern a line: a matching page is refused by
# line and pattern, never by the words that matched.
class PageTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup { @agent = create_user(name: "Alice").agents.sole }

  test "a matching line is refused by number and pattern; no list, or another workspace's, allows it" do
    page = @agent.pages.build(title: "T", body: "fine\nsee matter-4821 here")
    assert page.valid?
    @agent.workspace.update!(page_refusals: "\n  matter-\\d{4}  \n")
    assert_not page.valid?
    assert_equal [ "Body line 2 matches refused pattern matter-\\d{4}" ], page.errors.full_messages
    assert create_user(name: "Bob").agents.sole.pages.build(title: "T", body: page.body).valid?
  end

  test "a pattern that won't compile refuses every page" do
    @agent.workspace.update!(page_refusals: "matter-(")
    assert_equal [ "Body can't be checked: refused pattern matter-( is invalid or too slow" ],
      @agent.pages.build(title: "T", body: "fine").tap(&:valid?).errors.full_messages
  end

  test "each pattern runs with a one-second timeout, so a slow one can't hold a save" do
    assert_equal [ 1.0, "matter-(\\d+)+$" ], Page.refusal("matter-(\\d+)+$").then { [ it.timeout, it.source ] }
  end

  test "publish_page hands the refusal to the agent and saves nothing" do
    @agent.workspace.update!(page_refusals: "matter-\\d{4}")
    tool = Tool::PublishPage.new(Struct.new(:conversation, :agent, :user).new(@agent.conversation, @agent, @agent.user))
    error = assert_raises(Tool::Refusal) { tool.call(title: "T", body: "matter-4821") }
    assert_equal [ "Body line 1 matches refused pattern matter-\\d{4}", 0 ], [ error.message, @agent.pages.count ]
  end
end
