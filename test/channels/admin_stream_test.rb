require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# An admin's opened thread (Admin::Agents::ViewsController) refreshes over its
# own stream, which only an install admin hears. It carries refreshes, never
# the thread, and gives an admin nothing of the thread's own stream.
class AdminStreamTest < ActionCable::Channel::TestCase
  tests Turbo::StreamsChannel
  include AgentTestHelper

  setup do
    @bob = create_user(name: "Bob")
    @stream = Turbo::StreamsChannel.signed_stream_name([ @bob.agents.sole.conversation, :admin ])
  end

  test "only an install admin hears an agent's admin stream" do
    with_setting(:access, :admins, %w[ operator@example.com ]) do
      stub_connection current_user: create_user(name: "Operator")
      subscribe signed_stream_name: @stream
      assert subscription.confirmed?
      subscribe signed_stream_name: Turbo::StreamsChannel.signed_stream_name(@bob.agents.sole.conversation)
      assert subscription.rejected?

      # Only a thread has an admin stream: a workspace's or a person's, so named, is no one's.
      [ @bob.workspaces.first, @bob ].each do |record|
        subscribe signed_stream_name: Turbo::StreamsChannel.signed_stream_name([ record, :admin ])
        assert subscription.rejected?, record.class.name
      end

      stub_connection current_user: @bob
      subscribe signed_stream_name: @stream
      assert subscription.rejected?, "its own member, not an admin"
    end
  end
end
