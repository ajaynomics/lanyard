require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# Sidecar::FilesController serves an agent's current memory_lines read-only
# when requested with kind: "notes" so the sidecar can lazily mirror them to
# ~/notes/<key>.md on first computer use without editing any DB row.
class Sidecar::NotesMirrorTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    install_sidecar_settings
    @user = create_user(name: "Maya")
    @agent = @user.agents.sole
    @conversation = create_conversation(@agent)
  end
  teardown { remove_sidecar_settings }

  test "returns current memory_lines read-only in id order, excluding forgotten and superseded lines and other agents" do
    @agent.memory_lines.remember("dentist", "Dr. Park on Tuesday")
    @agent.memory_lines.remember("gift-ideas", "Old idea")
    @agent.memory_lines.remember("gift-ideas", "Wool scarf")
    @agent.memory_lines.remember("temporary", "Erase me")
    @agent.memory_lines.forget("temporary")

    other_agent = create_user(name: "Robin").agents.sole
    other_agent.memory_lines.remember("secret-plan", "Robin's note")

    before_count = @agent.memory_lines.count
    before_notes_count = @agent.notes.count

    post "/agent/files", headers: rails_bearer, as: :json, params: notes_params

    assert_response :ok
    assert_equal "no-store", response.headers["Cache-Control"]
    assert_equal({
      "notes" => [
        { "key" => "dentist", "body" => "Dr. Park on Tuesday" },
        { "key" => "gift-ideas", "body" => "Wool scarf" }
      ]
    }, response.parsed_body)
    assert_equal before_count, @agent.memory_lines.count, "mirroring reads only and writes no memory_lines"
    assert_equal before_notes_count, @agent.notes.count, "mirroring writes no legacy notes"
  end

  test "returns an empty list when the agent has no current notes" do
    post "/agent/files", headers: rails_bearer, as: :json, params: notes_params

    assert_response :ok
    assert_equal({ "notes" => [] }, response.parsed_body)
  end

  test "refuses unauthenticated, external, and cross-workspace requests" do
    @agent.memory_lines.remember("dentist", "Dr. Park")

    post "/agent/files", as: :json, params: notes_params
    assert_response :unauthorized

    post "/agent/files", headers: rails_bearer.merge("X-Forwarded-For" => "203.0.113.9"), as: :json, params: notes_params
    assert_response :not_found

    stranger = create_user(name: "Alex")
    post "/agent/files", headers: rails_bearer, as: :json, params: notes_params.merge(actorId: stranger.id.to_s)
    assert_response :forbidden
  end

  private
    def notes_params
      {
        kind: "notes",
        actorId: @user.id.to_s,
        workspaceId: @agent.id.to_s,
        conversationId: @conversation.durable_id
      }
    end
end
