require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# How many agents a person may have in a workspace is one answer
# (Workspace#agent_limit_for): the install's self-serve limit, or none for a
# team, an admin, or an install that sets none. The cap on a new agent counts
# against it, and her starter's advice to start a new agent is left out only
# where that limit is one: nobody is told of a New agent they can't make.
class Workspace::AgentLimitTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup do
    @person = create_user(name: "Sam", email: "sam@example.test")
    @workspace = @person.personal_workspace
  end

  test "self-serve with a limit of one: no advice, and a second agent is refused" do
    @workspace.update!(self_serve: true)
    with_setting(:app, :self_serve_agent_limit, 1) do
      assert_not advised?(@workspace.agents.sole)
      assert_raises(ActiveRecord::RecordInvalid) { @person.start_agent("Second") }
    end
  end

  test "an admin in a self-serve workspace: advice kept, no cap" do
    @workspace.update!(self_serve: true)
    with_setting(:access, :admins, %w[ sam@example.test ]) do
      with_setting(:app, :self_serve_agent_limit, 1) do
        assert advised?(@workspace.agents.sole)
        assert advised?(@person.start_agent("Second"))
      end
    end
  end

  test "self-serve where the install sets no limit: advice kept, no cap" do
    @workspace.update!(self_serve: true)
    with_setting(:app, :self_serve_agent_limit, nil) do
      assert advised?(@workspace.agents.sole)
      assert advised?(@person.start_agent("Second"))
    end
  end

  test "a team: advice kept, no cap" do
    with_setting(:app, :self_serve_agent_limit, 1) do
      assert advised?(@workspace.agents.sole)
      assert advised?(@person.start_agent("Second"))
    end
  end

  private
    # Whether the agent is told to suggest a new agent: as it reads its instructions, and, for one just made, as stored.
    def advised?(agent)
      advice = Agent.new_agent_advice
      agent.definition([])[:instructions].include?(advice) && (agent.previously_new_record? ? agent.instructions.include?(advice) : true)
    end
end
