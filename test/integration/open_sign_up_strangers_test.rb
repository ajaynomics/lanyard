require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/fake_ajent"

# Two strangers let in by open sign-up alone, each started in a self-serve
# workspace of their own with a starter, through the real OmniAuth strategy
# against a fake provider. Workspace membership alone keeps them apart: neither
# reaches the other's workspace, agent, thread or file, nor hears its streams.
class OpenSignUpStrangersTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include FakeAjentTestHelper

  MARK = "zqxs".freeze

  setup do
    @test_mode = OmniAuth.config.test_mode
    OmniAuth.config.test_mode = false
  end
  teardown { OmniAuth.config.test_mode = @test_mode }

  test "neither stranger reaches the other's workspace, agent, thread or file" do
    bea = sign_in_stranger("sub-bea", "bea@example.net")
    bea_agent = bea.agents.sole
    bea_agent.update!(instructions: "#{MARK} instructions")
    message = bea_agent.conversation.messages.create!(role: "user", content: "#{MARK} message", entry_id: 1, entry_key: "bea-1", author: bea)
    message.files.attach(io: StringIO.new("#{MARK}-file"), filename: "plan.txt", content_type: "text/plain")
    file = message.files.sole
    get agent_path(bea_agent)
    assert_response :success, "Bea reaches her own agent"

    ann = sign_in_stranger("sub-ann", "ann@example.net")
    assert_not_equal ann.personal_workspace, bea.personal_workspace
    assert_equal "Assistant", ann.agents.sole.name, "Ann has a starter of her own too"

    [ workspace_path(bea.personal_workspace), edit_workspace_path(bea.personal_workspace), agent_path(bea_agent),
      agent_channels_path(bea_agent), conversation_path(bea_agent.conversation),
      rails_blob_path(file, disposition: :attachment), rails_storage_proxy_path(file) ].each do |path|
      get path
      assert_includes [ 302, 404 ], response.status, "Ann reached #{path}"
      assert_not_includes response.body, MARK, path
    end
    patch agent_path(bea_agent), params: { agent: { name: "Taken over" } }
    assert_includes [ 302, 404 ], response.status
    assert_equal "Assistant", bea_agent.reload.name
    get root_path
    assert_not_includes response.body, MARK
  end

  private
    def sign_in_stranger(sub, email)
      sign_in_through FakeAjent.new(sub: sub, email: email)
      User.find_by!(oidc_sub: sub).tap { assert it.personal_workspace.self_serve?, "open sign-up made #{sub}'s workspace self-serve" } # tenancy-ok: test reads the person it signed in
    end
end

class OpenSignUpStrangersStreamsTest < ActionCable::Channel::TestCase
  test "neither stranger hears the other's streams, through either channel" do
    ann, bea = [ %w[ sub-ann ann@example.net Ann ], %w[ sub-bea bea@example.net Bea ] ].map do |sub, email, name|
      User.sign_in!(sub: sub, email: email, name: name).tap { assert it.personal_workspace.self_serve? }
    end
    bea_agent, bea_workspace = bea.agents.sole, bea.personal_workspace

    [ WorkspaceStreamsChannel, Turbo::StreamsChannel ].each do |channel|
      self.class.tests channel
      stub_connection current_user: ann
      [ [ bea_workspace, :conversations ], [ bea_workspace, :helpers ], bea_agent, [ bea_agent, :helpers ], bea_agent.conversation,
        [ bea, :connectors ], [ bea, :badge ] ].each do |streamables|
        subscribe signed_stream_name: Turbo::StreamsChannel.signed_stream_name(streamables)
        assert subscription.rejected?, "#{channel} let Ann hear #{streamables.inspect}"
      end

      stub_connection current_user: bea
      subscribe signed_stream_name: Turbo::StreamsChannel.signed_stream_name(bea_agent)
      assert subscription.confirmed?, "Bea hears her own agent"
    end
  end
end
