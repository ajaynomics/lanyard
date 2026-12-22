require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# bin/rails agents:append_playbook adds the starter's playbook (Agent.playbook,
# between its markers in config/agents/assistant/instructions.md) to the end of
# each agent's instructions that lack it. Nothing is removed or rewritten;
# DRY_RUN=1 writes nothing; EXCEPT_USER_IDS and EXCEPT_AGENT_IDS skip agents.
# It prints counts and agent ids, never instructions.
class Agent::AppendPlaybookTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("agents:append_playbook")
    @old = create_user(name: "Robin").agents.sole.tap { it.update_columns(instructions: "Keep my week tidy.\n\nNo calls before nine.") }
    @other = create_user(name: "Sam").agents.sole.tap { it.update_columns(instructions: "Chase the quotes.") }
    @new = create_user(name: "Nia").agents.sole
  end

  test "a new agent's instructions carry the playbook between its markers" do
    assert_includes @new.instructions, Agent.playbook
    assert Agent.playbook.start_with?(Agent::PLAYBOOK_START)
    assert Agent.playbook.end_with?(Agent::PLAYBOOK_END)
    assert_includes Agent.playbook, "8. Suggest the next useful step, from what you can do and what you know about your owner."
  end

  test "it appends the playbook at the end, the earlier words unchanged; a second run changes nothing" do
    said = append
    assert_equal "Keep my week tidy.\n\nNo calls before nine.\n\n#{Agent.playbook}", @old.reload.instructions
    assert_equal "Chase the quotes.\n\n#{Agent.playbook}", @other.reload.instructions
    assert_match(/^Appended to 2 agents: #{@old.id}, #{@other.id}$/, said)
    assert_match(/^Skipped 1 that have it: #{@new.id}$/, said)
    assert_no_match(/tidy|quotes|Lead with the answer/, said, "ids and counts only")

    before = Agent.order(:id).pluck(:instructions)
    assert_match(/^Appended to 0 agents: $/, append)
    assert_equal before, Agent.order(:id).pluck(:instructions)
  end

  test "an agent that has the playbook is skipped, whatever else it says" do
    @old.update_columns(instructions: "Mine first.\n\n#{Agent::PLAYBOOK_START}\nmy own copy")
    append
    assert_equal "Mine first.\n\n#{Agent::PLAYBOOK_START}\nmy own copy", @old.reload.instructions
  end

  test "a dry run writes nothing and lists the ids it would touch, the excluded and those that have it" do
    before = Agent.order(:id).pluck(:instructions)
    said = append("DRY_RUN" => "1", "EXCEPT_AGENT_IDS" => @other.id.to_s)
    assert_equal before, Agent.order(:id).pluck(:instructions)
    assert_match(/^Would append to 1 agents: #{@old.id}$/, said)
    assert_match(/^Skipped 1 excluded: #{@other.id}$/, said)
    assert_match(/^Skipped 1 that have it: #{@new.id}$/, said)
  end

  test "EXCEPT_USER_IDS skips agents of those owners, and EXCEPT_AGENT_IDS those agents" do
    append("EXCEPT_USER_IDS" => "#{@old.user_id}, 0")
    assert_equal "Keep my week tidy.\n\nNo calls before nine.", @old.reload.instructions
    assert_includes @other.reload.instructions, Agent::PLAYBOOK_START

    @other.update_columns(instructions: "Chase the quotes.")
    append("EXCEPT_AGENT_IDS" => @other.id.to_s, "EXCEPT_USER_IDS" => @old.user_id.to_s)
    assert_equal "Chase the quotes.", @other.reload.instructions
  end

  private
    def append(env = {})
      saved = ENV.to_h.slice("DRY_RUN", "EXCEPT_USER_IDS", "EXCEPT_AGENT_IDS")
      %w[ DRY_RUN EXCEPT_USER_IDS EXCEPT_AGENT_IDS ].each { ENV.delete(it) }
      ENV.update(env)
      capture_io { Rake::Task["agents:append_playbook"].execute }.first
    ensure
      %w[ DRY_RUN EXCEPT_USER_IDS EXCEPT_AGENT_IDS ].each { ENV.delete(it) }
      ENV.update(saved)
    end
end
