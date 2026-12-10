require "test_helper"
require "rake"
require_relative "../../test_helpers/agent_test_helper"

# workspaces:phone_line, the one way a workspace gets the line its agents call
# from (Tool::PlaceCall): the operator runs it, and the model's checks hold.
class PhoneLineTaskTest < ActiveSupport::TestCase
  include AgentTestHelper

  KEYS = %w[ WORKSPACE LINE ].freeze

  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("workspaces:phone_line")
    @workspace = create_user(name: "Maya").agents.sole.workspace
  end

  test "the operator gives a workspace its line, and takes it away" do
    assert_match "calls from 16135550100", run_task(WORKSPACE: @workspace.id, LINE: "+1 613 555 0100")
    assert_equal "16135550100", @workspace.reload.phone_line

    assert_match "has no line", run_task(WORKSPACE: @workspace.id, LINE: "")
    assert_nil @workspace.reload.phone_line
  end

  test "a line another workspace holds, one that isn't a line, or none named changes nothing" do
    create_user(name: "Bo").agents.sole.workspace.update!(phone_line: "16135550100")

    [ { WORKSPACE: @workspace.id, LINE: "16135550100" }, { WORKSPACE: @workspace.id, LINE: "phone" },
      { WORKSPACE: @workspace.id }, { LINE: "16135550199" }, { WORKSPACE: 0, LINE: "16135550199" } ].each do |env|
      assert_raises(SystemExit, env.inspect) { run_task(**env) }
    end
    assert_nil @workspace.reload.phone_line
  end

  private
    def run_task(**env)
      saved = KEYS.index_with { ENV[it] }
      KEYS.each { ENV.delete(it) }
      env.each { |key, value| ENV[key.to_s] = value.to_s }
      capture_io { Rake::Task["workspaces:phone_line"].execute }.first
    ensure
      saved.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    end
end
