require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# The sidecar says which image a conversation's Sprite runs, as the Sprites
# platform recorded it, when it makes or starts it.
class Sidecar::SpriteImagesControllerTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  IMAGE = "registry.example/acme/assistants-agent:4444444".freeze

  setup do
    install_sidecar_settings
    @conversation = create_conversation(create_user.agents.sole)
    @scope = invocation_payload(@conversation, tool: "current_time", arguments: {}).slice(:actorId, :workspaceId, :conversationId)
  end

  teardown { remove_sidecar_settings }

  test "the image is recorded on the conversation the sidecar names" do
    post "/agent/sprite_images", params: @scope.merge(image: IMAGE), headers: rails_bearer, as: :json
    assert_response :no_content
    assert_equal IMAGE, @conversation.reload.sprite_image
  end

  test "no image, one that is not a name, a stranger's bearer or another agent's conversation records nothing" do
    [ nil, "", 7, "two words", "x" * 300 ].each do |image|
      post "/agent/sprite_images", params: @scope.merge(image: image), headers: rails_bearer, as: :json
      assert_response :bad_request, image.inspect
    end
    post "/agent/sprite_images", params: @scope.merge(image: IMAGE), headers: {}, as: :json
    assert_response :unauthorized
    post "/agent/sprite_images", params: @scope.merge(image: IMAGE, conversationId: "99"), headers: rails_bearer, as: :json
    assert_response :not_found
    assert_nil @conversation.reload.sprite_image
  end
end
