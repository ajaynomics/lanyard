require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/passbolt_test_helper"

class SecretFieldsTest < ApplicationSystemTestCase
  include AgentTestHelper
  include PassboltTestHelper

  setup do
    install_sidecar_settings
    install_fake_passbolt
    mock_ajent_auth
    visit "/auth/ajent/callback"
  end

  teardown do
    remove_fake_passbolt
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "both fields in the ask-for-sign-in card mark the form as a credential handoff, not a login" do
    agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the test reads the person it signed in
    agent.create_computer!(provider: "sprites", state: "on")
    conversation = create_conversation(agent)
    arguments = { "name" => "Library", "site" => "https://library.example/login" }
    payload = invocation_payload(conversation, tool: "ask_for_sign_in", arguments:, call_id: "call_sign_in")
    outcome = Invocation.receive(conversation, task_id: payload[:taskId], call_id: payload[:callId],
      tool: "ask_for_sign_in", arguments: payload[:arguments], digest: payload[:digest])
    assert_equal "waiting", outcome[:status]

    visit approval_path(conversation.invocations.find_by!(call_id: "call_sign_in"))
    assert_text "Save a sign-in for #{agent}?"
    hints = "[autocomplete=off][data-1p-ignore=true][data-lpignore=true][data-bwignore=true][data-form-type=other]"
    assert_selector ".question__form input[type=text][aria-label='Username or email']#{hints}", count: 1
    assert_selector ".question__form input[type=password][aria-label=Password]#{hints}", count: 1
  end
end
