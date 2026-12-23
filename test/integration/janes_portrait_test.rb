require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Jane has one face: her drawing (public/brand), in the chat and its list as on home. One renamed has her initials.
class JanesPortraitTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  PORTRAIT = "img[src='/brand/jane-avatar.svg'][alt='']".freeze

  setup do
    install_sidecar_settings
    stub_request(:get, %r{#{SIDECAR}/v1/}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the test reads the person it signed in
    @conversation = create_conversation(@agent)
  end

  teardown { remove_sidecar_settings }

  test "in her chat, her portrait is at the top, beside her words and in the list" do
    name_agent(@agent, "Jane")
    get conversation_page_path(@conversation)

    [ ".chat__heading", ".chat__empty .ui-message", ".chat-sidebar" ].each do |place|
      assert_select "#{place} .ui-avatar[aria-hidden=true] #{PORTRAIT}"
    end
  end

  test "renamed, she has her initials and no portrait" do
    name_agent(@agent, "Robin")
    get conversation_page_path(@conversation)

    assert_select ".chat__heading .ui-avatar[data-initials=R]"
    assert_select ".ui-avatar img", count: 0
  end
end
