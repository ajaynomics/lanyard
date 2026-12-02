require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

class Sidecar::KongCredentialsControllerTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    install_sidecar_settings
    @alice = create_user(name: "Alice")
    @agent = @alice.agents.sole
    @workspace = @agent.workspace
  end

  teardown { remove_sidecar_settings }

  test "returns configured false when workspace has no Kong credentials" do
    post "/agent/kong_credentials", params: { actorId: @alice.id.to_s, workspaceId: @agent.id.to_s }, headers: rails_bearer, as: :json

    assert_response :ok
    assert_equal({ "configured" => false }, response.parsed_body)
  end

  test "returns workspace Kong baseUrl and apiKey when configured" do
    @workspace.update!(kong_base_url: "https://alice.kong.example.com/bedrock", kong_virtual_key: "vk-alice-9999")

    post "/agent/kong_credentials", params: { actorId: @alice.id.to_s, workspaceId: @agent.id.to_s }, headers: rails_bearer, as: :json

    assert_response :ok
    assert_equal(
      { "configured" => true, "baseUrl" => "https://alice.kong.example.com/bedrock", "apiKey" => "vk-alice-9999" },
      response.parsed_body
    )
  end

  test "refuses unauthenticated, proxied, and cross-user requests" do
    @workspace.update!(kong_base_url: "https://alice.kong.example.com/bedrock", kong_virtual_key: "vk-alice-9999")
    mallory = create_user(name: "Mallory")

    post "/agent/kong_credentials", params: { actorId: @alice.id.to_s, workspaceId: @agent.id.to_s }, as: :json
    assert_response :unauthorized

    post "/agent/kong_credentials", params: { actorId: @alice.id.to_s, workspaceId: @agent.id.to_s },
      headers: rails_bearer.merge("X-Forwarded-For" => "203.0.113.10"), as: :json
    assert_response :not_found

    post "/agent/kong_credentials", params: { actorId: mallory.id.to_s, workspaceId: @agent.id.to_s }, headers: rails_bearer, as: :json
    assert_response :forbidden
  end
end
