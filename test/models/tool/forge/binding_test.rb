require "test_helper"
require_relative "../../../test_helpers/agent_test_helper"

class Tool::Forge::BindingTest < ActiveSupport::TestCase
  include AgentTestHelper

  REPOS = %w[ sample/one sample/two sample/three sample/four sample/five sample/six ].freeze

  setup { @agent = create_user.agents.sole }

  test "fits? checks String type, byte length limit, and pattern" do
    assert Tool::Forge::Binding.fits?("slate", Tool::Forge::Binding::NAMESPACE, limit: 64)
    assert Tool::Forge::Binding.fits?("a" * 64, Tool::Forge::Binding::NAMESPACE, limit: 64)
    assert_not Tool::Forge::Binding.fits?("a" * 65, Tool::Forge::Binding::NAMESPACE, limit: 64)
    assert_not Tool::Forge::Binding.fits?(:slate, Tool::Forge::Binding::NAMESPACE, limit: 64)
    assert_not Tool::Forge::Binding.fits?("-bad", Tool::Forge::Binding::NAMESPACE, limit: 64)
    assert_not Tool::Forge::Binding.fits?("ab\u00e9", /\A.+\z/, limit: 3)
  end

  test "for returns a binding only when agent, workspace, namespace, socket, and six single-org repos match" do
    valid = {
      agent_id: @agent.id.to_s,
      workspace_id: @agent.workspace_id.to_s,
      branch_namespace: "review",
      socket_path: "/run/forge/worker.sock",
      repos: REPOS.join(", ")
    }

    with_forge(valid) do
      binding = Tool::Forge::Binding.for(@agent)
      assert_not_nil binding
      assert_equal "/run/forge/worker.sock", binding.socket_path
      assert_nil Tool::Forge::Binding.for(Agent.new(id: @agent.id, workspace_id: @agent.workspace_id))
    end

    invalid_cases = {
      wrong_agent: { agent_id: (@agent.id + 1).to_s },
      wrong_workspace: { workspace_id: (@agent.workspace_id + 1).to_s },
      bad_namespace: { branch_namespace: "bad/ns" },
      long_namespace: { branch_namespace: "a" * 65 },
      bad_socket: { socket_path: "/run/forge/worker.txt" },
      traversal_socket: { socket_path: "/run/../worker.sock" },
      five_repos: { repos: REPOS.first(5).join(",") },
      duplicate_repo: { repos: (REPOS.first(5) + [ REPOS.first ]).join(",") },
      mixed_orgs: { repos: (REPOS.first(5) + [ "other/six" ]).join(",") },
      malformed_repo: { repos: (REPOS.first(5) + [ "sample/six/extra" ]).join(",") }
    }

    invalid_cases.each do |label, override|
      with_forge(valid.merge(override)) do
        assert_nil Tool::Forge::Binding.for(@agent), label
      end
    end
  end

  test "allows? checks wire validity, configured repo, and push branch namespace" do
    binding = Tool::Forge::Binding.new(REPOS, "review", "/run/forge/worker.sock")
    sha = "a" * 40
    push = { "verb" => "push", "repo" => "sample/one", "branch" => "review/topic", "expected_head" => "absent", "revision" => sha }

    assert binding.allows?({ "verb" => "diff", "repo" => "sample/one", "base" => "main", "head" => "review/topic" })
    assert_not binding.allows?({ "verb" => "diff", "repo" => "sample/other", "base" => "main", "head" => "review/topic" })
    assert_not binding.allows?({ "verb" => "unknown", "repo" => "sample/one" })

    assert binding.allows?(push)
    assert_not binding.allows?(push.merge("branch" => "main"))
    assert_not binding.allows?(push.merge("branch" => "review-other/topic"))
    assert_not binding.allows?(push.merge("repo" => "sample/other"))
  end

  private
    def with_forge(values)
      settings = Rails.application.config.x.forge
      previous = values.keys.index_with { settings[it] }
      values.each { |key, value| settings[key] = value }
      yield
    ensure
      previous.each { |key, value| settings[key] = value }
    end
end
