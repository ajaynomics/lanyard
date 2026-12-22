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

  test "the sidecar's internal-host requests to sprite_images and errors pass production's host check" do
    reported = []
    subscriber = Struct.new(:events) do
      def report(error, handled:, severity:, context:, source: nil)
        events << { error: error, handled: handled, severity: severity, context: context }
      end
    end.new(reported)
    Rails.error.subscribe(subscriber)

    guard = ActionDispatch::HostAuthorization.new(Rails.application, [ "app.example" ], **Rails.application.config.host_authorization)
    reach = ->(method, path, body = nil) do
      env = Rack::MockRequest.env_for("http://lanyard-web#{path}", method:, input: body&.to_json,
        "CONTENT_TYPE" => "application/json", "HTTP_AUTHORIZATION" => "Bearer #{RAILS_TOKEN}")
      status, _, answer = guard.call(env)
      answer.close if answer.respond_to?(:close)
      status
    end

    assert_equal 204, reach.("POST", "/agent/sprite_images", @scope.merge(image: IMAGE))
    assert_equal IMAGE, @conversation.reload.sprite_image
    assert_equal 204, reach.("POST", "/agent/errors", {
      category: "sprite_image_report_failed",
      message: "sidecar: ERROR: computer b23-c12 image report failed: Error (HTTP 403)"
    })
    assert_equal "sprite_image_report_failed", reported.sole[:context][:category]
    assert_kind_of Sidecar::ErrorsController::SidecarError, reported.sole[:error]
    assert_equal 403, reach.("GET", "/agent/sprite_images")
    assert_equal 403, reach.("GET", "/agent/errors")
  ensure
    Rails.error.unsubscribe(subscriber) if subscriber
  end
end
