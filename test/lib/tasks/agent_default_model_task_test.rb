require "test_helper"
require "rake"
require_relative "../../test_helpers/agent_test_helper"

# agents:use_install_default_model moves one agent onto the install's default
# model and thinking level, through the model's own checks.
class AgentDefaultModelTaskTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("agents:use_install_default_model")
    @agent = create_user(name: "Marco").agents.sole
  end

  test "the operator moves one agent onto the install's default model and thinking level" do
    other = create_user(name: "Robin").agents.sole
    with_install_default("anthropic/claude-sonnet-5-5", "high") do
      assert_match "anthropic/claude-sonnet-5-5 at high", run_task(AGENT_ID: @agent.id)
    end
    assert_equal [ "anthropic/claude-sonnet-5-5", "high" ], @agent.reload.values_at(:model, :thinking_level)
    assert_equal "local/stand-in", other.reload.model
  end

  test "no agent, no default, or a model this install doesn't offer changes nothing" do
    with_install_default("anthropic/claude-sonnet-5-5", "high") do
      assert_raises(SystemExit) { run_task }
      assert_raises(SystemExit) { run_task(AGENT_ID: 0) }
    end
    assert_raises(SystemExit) { run_task(AGENT_ID: @agent.id) }
    with_install_default("anthropic/claude-unoffered", "high") do
      assert_raises(ActiveRecord::RecordInvalid) { run_task(AGENT_ID: @agent.id) }
    end
    assert_equal "local/stand-in", @agent.reload.model
  end

  private
    def with_install_default(model, thinking_level, &)
      with_setting(:app, :default_model, model) { with_setting(:app, :default_thinking_level, thinking_level, &) }
    end

    def run_task(**env)
      saved = ENV["AGENT_ID"]
      ENV.delete("AGENT_ID")
      env.each { |key, value| ENV[key.to_s] = value.to_s }
      capture_io { Rake::Task["agents:use_install_default_model"].execute }.first
    ensure
      saved.nil? ? ENV.delete("AGENT_ID") : ENV["AGENT_ID"] = saved
    end
end
