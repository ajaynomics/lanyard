require "application_system_test_case"
require_relative "../../test_helpers/agent_test_helper"

# Release journey 1: an owner opens Settings → Models,
# pastes her own Claude plan token, saves it, and her assistant's next message
# thinks on her plan; before it, she thinks on the install's plan, lent with no
# key of hers (Agent#basic_plan?). The owner is self-serve; every name, number and
# token here is made up.
class ReleaseSubscriptionsTest < ApplicationSystemTestCase
  include AgentTestHelper

  CLAUDE = "anthropic/claude-opus-5-5".freeze
  HER_PLAN = "sk-ant-oat01-made-up-plan-token-for-tests-only-q7r8".freeze

  setup do
    install_sidecar_settings
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/\d+(\?.*)?\z}).to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/\d+/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    @sent = Queue.new
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/\d+/submissions}).to_return { |request|
      @sent << JSON.parse(request.body)
      { status: 202, body: { id: 3, status: "placed" }.to_json }
    }

    sign_in_via_ajent(subject: "owner-mara", email: "mara.quill@example.com", name: "Mara Quill")
    @owner = User.find_by!(oidc_sub: "owner-mara") # tenancy-ok: the person this test signed in
    @assistant = @owner.agents.sole
    @assistant.update!(phone_number: "15555550100")
    @assistant.update_column(:model, CLAUDE)
    @assistant.workspace.update!(self_serve: true)
    @conversation = create_conversation(@assistant)
  end

  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "an owner on the install's plan pastes her own Claude plan token on Settings → Models, and her assistant's next message thinks on her plan" do
    lent = sidecar_answer
    assert lent["allowed"], "before she saves one, her assistant thinks on the install's plan: #{lent}"
    assert_nil lent["modelCredential"], "on the install's plan, no key of hers"

    visit settings_path
    within(".settings__nav") { click_link "Models" }
    assert_selector "h1", text: "Models"
    select "Claude plan (paid)", from: "What you’re adding"
    fill_in "Token or key", with: HER_PLAN
    click_on "Save"

    assert_text "Saved. Your Claude plan now runs Claude models for your office, from the next message. An assistant with its own Claude plan, key or gateway keeps that."
    within("#credentials") { assert_text "ends in q7r8" }
    assert_no_text HER_PLAN

    visit conversation_path(@conversation)
    wait_for_live_updates
    wait_for_ready_composer
    find("#composer textarea").send_keys("Find me a quiet table for two on Friday", :enter)
    sent = @sent.pop(timeout: Capybara.default_max_wait_time)
    assert sent, "her message reached the sidecar"
    assert_includes sent.fetch("content"), "Find me a quiet table for two on Friday"

    answer = sidecar_answer
    assert answer["allowed"], "her assistant may think: #{answer}"
    assert_equal({ "kind" => "claude_sub", "key" => HER_PLAN }, answer["modelCredential"], "her next message thinks on her plan")
  end

  private
    # What the sidecar hears from Rails when her assistant's message asks the
    # model: whether it may, and the sign-in to send it on. Asked as
    # the sidecar asks, of the running app, from inside the host.
    def sidecar_answer
      server = Capybara.current_session.server
      request = Net::HTTP::Post.new("/agent/accesses", "Content-Type" => "application/json", "Host" => "localhost", **rails_bearer)
      request.body = { actorId: @assistant.user_id.to_s, workspaceId: @assistant.id.to_s, gateway: false, model: CLAUDE }.to_json
      response = Net::HTTP.start(server.host, server.port) { it.request(request) }
      assert_equal "200", response.code, response.body
      JSON.parse(response.body)
    end
end
