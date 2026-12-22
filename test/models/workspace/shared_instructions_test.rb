require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

class Workspace::SharedInstructionsTest < ActiveSupport::TestCase
  include AgentTestHelper

  test "instructions_prompt is empty when blank and renders the labelled workspace block when present" do
    owner = create_user(name: "Alice", email: "alice@example.test")
    workspace = Workspace.make(name: "Field", owner: owner)

    assert_equal "", workspace.instructions_prompt

    workspace.update!(instructions: "  Use metric units.  ")
    expected = "\n\n#{Workspace::SharedInstructions::PROMPT_HEADING}\n\n" \
      "Every agent in Field follows these, beside your own instructions above. Only its owner changes them; " \
      "to suggest a change, call change_yourself with scope \"workspace\".\n\nUse metric units."
    assert_equal expected, workspace.instructions_prompt

    workspace.update!(instructions: "   ")
    assert_equal "", workspace.instructions_prompt
  end
end
