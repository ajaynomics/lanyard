require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# Acceptance browser proof for PR #1653: at both phone
# (390x844) and desktop (1280x900) widths, with stubbed upstream /v1/models and
# sidecar (zero live accounts or gateways):
#   1. Empty state links to gateway setup when no setup exists.
#   2. Adding a gateway + pressing "Refresh models" surfaces ONLY the refreshed
#      gateway models in the model picker (unconfigured providers are absent).
#   3. A harmless two-tool turn renders BOTH tool rows cleanly with no horizontal
#      overflow, CSP violations, or SEVERE browser console errors, saving
#      screenshots at both widths.
class GatewayModelPickerAcceptanceTest < ApplicationSystemTestCase
  include AgentTestHelper

  ALLOWED_MODELS = %w[
    anthropic/claude-opus-5-5
    anthropic/claude-sonnet-5-5
    anthropic-api/claude-sonnet-5-5
    openai-codex/gpt-6.1-sol
    google-ai-ultra/gemini-4-neon
  ].freeze

  SIDECAR_CATALOGUE = [
    { id: "anthropic/claude-opus-5-5", name: "Claude Opus 5.5", thinkingLevels: %w[ off low medium high ] },
    { id: "anthropic/claude-sonnet-5-5", name: "Claude Sonnet 5.5", thinkingLevels: %w[ off low medium high ] },
    { id: "anthropic-api/claude-sonnet-5-5", name: "Claude Sonnet 5.5", thinkingLevels: %w[ off low medium high ] },
    { id: "openai-codex/gpt-6.1-sol", name: "GPT-6.1 Sol", thinkingLevels: %w[ low medium high ] },
    { id: "google-ai-ultra/gemini-4-neon", name: "Gemini 4 Neon", thinkingLevels: %w[ low medium high ] }
  ].freeze

  setup do
    install_sidecar_settings
    @previous_resolver = McpServer::Address.resolver
    McpServer::Address.resolver = ->(_host) { [ "93.184.216.34" ] }
  end

  teardown do
    McpServer::Address.resolver = @previous_resolver
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
    test "at #{width}px, add gateway, press Refresh models, verify filtered picker and two-tool turn" do
      page.current_window.resize_to(width, height)

      sign_in_via_ajent(subject: "gw-accept-#{width}", email: "owner-#{width}@example.test", name: "Owner")
      owner = User.find_by!(oidc_sub: "gw-accept-#{width}") # tenancy-ok: the signed-in person
      owner.update!(show_work: true)
      workspace = owner.personal_workspace
      agent = owner.agents.sole
      conversation = create_conversation(agent, durable_id: "gw-#{width}")

      stub_request(:get, "#{SIDECAR}/v1/models")
        .to_return(body: { models: SIDECAR_CATALOGUE, signedIn: [] }.to_json)
      stub_request(:get, "#{SIDECAR}/v1/conversations/gw-#{width}").with(query: hash_including({}))
        .to_return(body: { status: "idle", failure: nil, pendingInputs: [], queued: [] }.to_json)
      entries_stub = stub_request(:get, "#{SIDECAR}/v1/conversations/gw-#{width}/entries").with(query: hash_including({}))
        .to_return(body: { entries: [], cursor: nil, more: false }.to_json)
      stub_request(:post, "#{SIDECAR}/v1/conversations/gw-#{width}/submissions")
        .to_return(status: 202, body: { id: 1, status: "running" }.to_json)

      first_models = stub_request(:get, "https://gateway.example.test/v1/models")
        .with(headers: { "Apikey" => "gw-made-up-key-1234" })
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
          body: { data: [ { id: "bedrock/claude-sonnet-5-5" } ] }.to_json)
      # It answers a short real message as a gateway does, so the key is saved (Credential#gateway_refusal).
      stub_request(:post, "https://gateway.example.test/v1/messages")
        .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { id: "msg_1", type: "message", model: "bedrock/claude-sonnet-5-5", content: [ { type: "text", text: "ok" } ] }.to_json)

      with_setting(:pi_durable, :models, ALLOWED_MODELS) do
        # 0. Before setup: model picker shows empty state linking to workspace Models page.
        visit agent_path(agent)
        install_csp_probe
        assert_selector "#agent_model_empty a", text: "Connect a subscription, API key or gateway"
        assert_no_selector "select[name='agent[model]']"
        assert_fits(width, "#agent_model_empty")
        assert_no_browser_errors

        # 1. Follow the empty-state link and add a gateway.
        click_on "Connect a subscription, API key or gateway"
        assert_current_path workspace_credentials_path(workspace)
        install_csp_probe

        select "Gateway", from: "What you’re adding"
        fill_in "Gateway address", with: "gateway.example.test"
        fill_in "Token or key", with: "gw-made-up-key-1234"
        click_on "Save"

        assert_selector "#credentials .ui-row", text: /Gateway\s+ends in 1234/
        assert_fits(width, "#credentials .ui-row")
        assert_no_browser_errors

        # 2. Press "Refresh models" with an updated stubbed upstream /v1/models list.
        remove_request_stub(first_models)
        stub_request(:get, "https://gateway.example.test/v1/models")
          .with(headers: { "Apikey" => "gw-made-up-key-1234" })
          .to_return(status: 200, headers: { "Content-Type" => "application/json" },
            body: { data: [ { id: "bedrock/claude-opus-5-5" }, { id: "custom/claude-sonnet-5-5" } ] }.to_json)

        click_on "Refresh models"
        assert_selector "#flash .flash", text: "Refreshed models from your gateway."
        assert_fits(width, "#credentials .ui-row")
        assert_no_browser_errors

        # 3. Verify refreshed gateway models appear in the picker and unconfigured models do not.
        visit agent_path(agent)
        install_csp_probe
        assert_no_selector "#agent_model_empty"
        assert_selector "#agent_model option[value='own-gateway/bedrock/claude-opus-5-5']"
        assert_selector "#agent_model option[value='own-gateway/custom/claude-sonnet-5-5']"
        ALLOWED_MODELS.each do |unconfigured|
          assert_no_selector "#agent_model option[value='#{unconfigured}']"
        end

        select "Claude Opus 5.5 · Gateway", from: "Model"
        assert_selector "#settings_saved > span", text: "Saved", visible: :all
        assert_equal "own-gateway/bedrock/claude-opus-5-5", agent.reload.model
        assert_fits(width, "#agent_model")
        assert_no_browser_errors
        save_acceptance_screenshot("gateway_picker_#{width}.png")

        # 4. Run a harmless two-tool turn and assert BOTH tool rows render cleanly at this width.
        visit conversation_path(conversation)
        install_csp_probe
        wait_for_live_updates
        wait_for_ready_composer

        find("#composer textarea").send_keys("Check my notes and weather", :enter)
        assert_selector "#messages", text: "Check my notes and weather"

        remove_request_stub(entries_stub)
        stub_request(:get, "#{SIDECAR}/v1/conversations/gw-#{width}/entries").with(query: hash_including({}))
          .to_return(body: {
            entries: [
              { id: "1", entryId: 1, role: "user", content: "Check my notes and weather" },
              { id: "2", entryId: 2, role: "assistant", content: "Checked both for you.",
                toolCalls: [
                  { id: "call_notes_#{width}", name: "list_notes", arguments: {} },
                  { id: "call_search_#{width}", name: "web_search", arguments: { query: "Toronto weather" } }
                ] },
              { id: "3", entryId: 3, role: "toolResult", toolName: "list_notes", toolCallId: "call_notes_#{width}",
                content: "No saved notes yet." },
              { id: "4", entryId: 4, role: "toolResult", toolName: "web_search", toolCallId: "call_search_#{width}",
                content: "Sunny, 18C in Toronto." }
            ],
            cursor: 4, more: false
          }.to_json)

        ConversationSyncJob.perform_now(conversation, refresh: true)

        assert_selector "#messages", text: "Checked both for you."
        # The two calls fold into one closed row (Message::ToolCallGroup); opened, both show.
        assert_selector "details.tool-call-group:not([open]) > summary", text: "Ran list notes, web search", count: 1
        assert_no_selector ".tool-call", visible: true
        find("details.tool-call-group:not([open]) > summary", text: "Ran list notes, web search").click
        assert_selector ".tool-call", count: 2
        assert_selector ".tool-call", text: /Ran list notes/
        assert_selector ".tool-call", text: /Ran web search/
        assert_fits(width, ".tool-call-group", ".tool-call")
        assert_no_browser_errors
        save_acceptance_screenshot("gateway_two_tools_#{width}.png")
      end
    end
  end

  private
    def assert_fits(width, *selectors)
      assert_operator page.evaluate_script("document.documentElement.scrollWidth"), :<=, width,
        "the page scrolls sideways at #{width}px"
      selectors.each do |selector|
        boxes = page.evaluate_script(<<~JS)
          Array.from(document.querySelectorAll(#{selector.to_json})).map(el => {
            const r = el.getBoundingClientRect()
            return [r.left, r.right, r.width]
          })
        JS
        assert boxes.any?, "no element matched #{selector} at #{width}px"
        boxes.each do |box|
          assert box[0] >= 0 && box[1] <= width && box[2].positive?, "#{selector} at #{width}px: #{box.inspect}"
        end
      end
    end

    def install_csp_probe
      page.execute_script(<<~JS)
        window.__cspViolations = window.__cspViolations || []
        if (!window.__cspProbeInstalled) {
          window.__cspProbeInstalled = true
          document.addEventListener("securitypolicyviolation", e => window.__cspViolations.push(`${e.violatedDirective}: ${e.blockedURI}`))
        }
      JS
    end

    def assert_no_browser_errors
      csp = page.evaluate_script("window.__cspViolations || []")
      assert_empty csp, "CSP violations: #{csp.inspect}"
      severe = page.driver.browser.logs.get(:browser).select { it.level == "SEVERE" }.map(&:message)
      assert_empty severe, "browser console errors: #{severe.inspect}"
    end

    def save_acceptance_screenshot(filename)
      dir = Rails.root.join("tmp/screenshots")
      FileUtils.mkdir_p(dir)
      page.save_screenshot(dir.join(filename))
    end
end
