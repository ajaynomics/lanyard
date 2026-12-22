require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# A message the sidecar never answers, try after try, says so under itself, in
# the self-serve lines on a self-serve install (with the support address as a
# mail link), and still does on a fresh load. The thread is not marked stopped.
class UnsentMessageTest < ApplicationSystemTestCase
  include AgentTestHelper
  include ActiveJob::TestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the test reads the person it signed in
    @agent.workspace.update!(self_serve: true)
    @agent.update!(name: "Iris")
    @conversation = create_conversation(@agent)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/[^/]+/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/[^/?]+(\?.*)?\z}).to_return(body: { status: "idle" }.to_json)
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_timeout
  end

  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "a message that never went says so under it, after a fresh load too, at 390" do
    support = DurableAssistants.config(:app, :support_address)
    line = "Iris didn’t get this message. Send it again in a few minutes. If it still fails, write to #{support}."
    page.current_window.resize_to(390, 844)
    visit conversation_path(@conversation)
    find("#composer textarea").fill_in(with: "Hello")
    find("#composer textarea").send_keys(:enter)
    wait_until("the send to be handed on") { @conversation.submissions.exists? }
    wait_until("its retry to be queued") { enqueued_jobs.any? { it["job_class"] == "ConversationDeliveryJob" } }

    5.times { perform_enqueued_jobs(only: ConversationDeliveryJob) }
    visit conversation_path(@conversation)

    within ".message--unsent" do
      assert_text "Hello"
      assert_selector ".message__unsent", exact_text: line
      assert_selector ".message__unsent a[href='mailto:#{support}']", text: support
    end
    assert_no_text "Stopped"
  end
end
