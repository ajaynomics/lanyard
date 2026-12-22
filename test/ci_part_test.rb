require "test_helper"
require "open3"

# CI_PART lets one commit's run be split across machines: "rails" runs
# everything but System and the agent sidecar, "system" runs Setup plus System,
# "agent" runs the agent sidecar alone, and "app" is all but
# the agent sidecar (beside that lane). Together the parts must cover every step of the whole run, with no
# step lost.
class CiPartTest < ActiveSupport::TestCase
  AGENT = "Tests: Agent sidecar".freeze
  CONFIGS = {
    "config/ci.rb" => [ {}, %w[ rails system agent ] ],
    "config/ci/postgresql.rb" => [ { "SCHEMA" => "db/postgresql_ci_schema.rb" }, %w[ rails system ] ]
  }.freeze

  CONFIGS.each do |config, (env, parts)|
    test "#{config}: the #{parts.to_sentence} parts together run every step, and only system runs System" do
      all = step_titles(config, env)
      split = parts.index_with { step_titles(config, env.merge("CI_PART" => it)) }

      assert_equal all.sort, split.values.reduce(:|).sort
      assert_includes split["system"], "Tests: System"
      assert_not_includes split["rails"], "Tests: System"
      assert_not_includes split["system"], "Tests: Rails"
    end

    test "#{config}: an unknown CI_PART fails loudly" do
      _out, status = run_config(config, env.merge("CI_PART" => "sytem"))

      assert_not status.success?
    end
  end

  test "config/ci.rb: the whole run has the agent sidecar, and only the agent part has it besides" do
    all = step_titles("config/ci.rb", {})
    parts = %w[ rails system app agent ].index_with { step_titles("config/ci.rb", "CI_PART" => it) }

    assert_includes all, AGENT
    assert_equal [ AGENT ], parts["agent"]
    parts.except("agent").each { |part, steps| assert_not_includes steps, AGENT, part }
  end

  test "config/ci.rb: app is every step of the whole run but the agent sidecar" do
    assert_equal step_titles("config/ci.rb", {}) - [ AGENT ], step_titles("config/ci.rb", "CI_PART" => "app")
  end

  private
    def step_titles(config, env)
      out, status = run_config(config, env)
      assert status.success?, out
      out.lines.map(&:chomp)
    end

    def run_config(config, env)
      script = <<~RUBY
        class CI
          def self.run(*, &block) = new.instance_eval(&block)
          def group(*, **, &block) = instance_eval(&block)
          def step(title, *) = puts(title)
          def success? = true
        end
        load(#{Rails.root.join(config).to_s.inspect})
      RUBY
      Open3.capture2e({ "CI_PART" => nil, "CI_CHANGED_FROM" => "deadbeef" }.merge(env), RbConfig.ruby, "-e", script)
    end
end
