require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"

# A self-serve owner's account and Connections pages in her words; an ordinary owner's as they were.
class SelfServeSettingsPagesTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include EmailTestHelper

  # Mail for her assistant, at a short domain.
  setup do
    install_sidecar_settings
    install_email_settings
    Rails.application.config.x.mail[:domain] = "mail.example"
    sign_in_via_ajent
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @agent = @user.agents.sole
    @workspace = @agent.workspace
    @workspace.update!(self_serve: true)
    stub_request(:get, %r{#{SIDECAR}/v1/}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
  end

  teardown do
    remove_email_settings
    remove_sidecar_settings
  end

  test "her account page has no Approvals heading above Before she acts, and one way to its name" do
    get workspace_path(@workspace)
    assert_select "#approval_policy", text: /Before she acts/
    assert_select "#approval_policy h2", count: 0
    assert_select "h2", text: "Name", count: 0
    assert_select "input[name='workspace[app_name]']", count: 0
    assert_select ".page__actions a[href=?]", edit_workspace_path(@workspace), text: "Change name"
  end

  test "her Connections say Connected and Add one, an ordinary owner's as they were" do
    get workspace_connectors_path(@workspace)
    assert_select "#connectors_yours", text: "Connected"
    assert_select "#gallery_title", text: "Add one"

    @workspace.update!(self_serve: false)
    get workspace_connectors_path(@workspace)
    assert_select "#connectors_yours", text: "Your connections"
    assert_select "#gallery_title", text: "Add a connection"
  end
end
