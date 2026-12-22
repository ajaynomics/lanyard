require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class AlertMailerTest < ActionMailer::TestCase
  include AgentTestHelper

  test "sprite_rebase_failed names the sprite, computer, conversation, and target image" do
    user = create_user(name: "Maya", email: "maya@example.test")
    agent = user.agents.sole
    conversation = create_conversation(agent)
    computer = agent.create_computer!(provider: "sprites", state: "on")
    image = "registry.example.test/acme/assistants-agent:4444444"

    mail = with_setting(:pi_durable, :computer_image, image) do
      AlertMailer.sprite_rebase_failed(computer, conversation, to: "ops@example.test").deliver_now
    end

    assert_equal [ "ops@example.test" ], mail.to
    assert_equal "Sprite rebase failed for computer #{computer.id}", mail.subject
    body = mail.body.to_s
    assert_includes body, "Sprite #{computer.name}-c#{conversation.durable_id} (computer #{computer.id}, conversation #{conversation.id}) failed to rebase onto #{image}."
    assert_includes body, "It may not start until rebased again."
  end
end
