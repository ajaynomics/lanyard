require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/fake_ajent"

# Two strangers, each alone in a self-serve workspace of their own, kept apart
# by workspace membership alone (docs/design/workspaces.md). Both sign in
# through the real OmniAuth strategy against a fake provider. Open sign-up, which
# marks such a workspace self-serve as it is made, is not on main yet, so each
# is marked here as it would be; everything after that runs through the app.
module SelfServeStrangers
  MARK = "zqxs".freeze

  def sign_in_stranger(sub, email)
    sign_in_through FakeAjent.new(sub: sub, email: email)
    User.find_by!(oidc_sub: sub).tap { it.personal_workspace.update!(self_serve: true) } # tenancy-ok: test reads the person it signed in
  end
end

class SelfServeStrangersTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include FakeAjentTestHelper
  include SelfServeStrangers

  setup do
    @test_mode = OmniAuth.config.test_mode
    OmniAuth.config.test_mode = false
  end
  teardown { OmniAuth.config.test_mode = @test_mode }

  test "neither stranger reaches the other's workspace, agent, thread or file" do
    bea = sign_in_stranger("sub-bea", "member@example.com")
    bea_agent = bea.agents.sole
    bea_agent.update!(instructions: "#{MARK} instructions")
    message = bea_agent.conversation.messages.create!(role: "user", content: "#{MARK} message", entry_id: 1, entry_key: "bea-1", author: bea)
    message.files.attach(io: StringIO.new("#{MARK}-file"), filename: "plan.txt", content_type: "text/plain")
    file = message.files.sole

    get agent_path(bea_agent)
    assert_response :success, "Bea reaches her own agent"

    ann = sign_in_stranger("sub-ann", "operator@example.com")
    assert ann.personal_workspace.self_serve?
    assert_not_equal ann.personal_workspace, bea.personal_workspace

    [ workspace_path(bea.personal_workspace), edit_workspace_path(bea.personal_workspace), agent_path(bea_agent),
      agent_channels_path(bea_agent), conversation_path(bea_agent.conversation),
      rails_blob_path(file, disposition: :attachment), rails_storage_proxy_path(file) ].each do |path|
      get path
      assert_includes [ 302, 404 ], response.status, "Ann reached #{path}"
      assert_not_includes response.body, MARK, path
      follow_redirect! while response.redirect? && !response.location.include?(bea_agent.id.to_s)
      assert_not_includes response.body, MARK, path
    end

    patch agent_path(bea_agent), params: { agent: { name: "Taken over" } }
    assert_includes [ 302, 404 ], response.status
    assert_equal "Assistant", bea_agent.reload.name

    get root_path
    assert_response :success
    assert_not_includes response.body, MARK
  end
end

class SelfServeStrangersStreamsTest < ActionCable::Channel::TestCase
  include AgentTestHelper

  test "neither stranger hears the other's streams, through either channel" do
    ann = User.sign_in!(sub: "sub-ann", email: "operator@example.com", name: "Ann").tap { it.personal_workspace.update!(self_serve: true) }
    bea = User.sign_in!(sub: "sub-bea", email: "member@example.com", name: "Bea").tap { it.personal_workspace.update!(self_serve: true) }
    bea_agent = bea.start_agent("Bea's helper")
    bea_workspace = bea.personal_workspace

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
