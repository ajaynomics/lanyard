require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# A workspace's Models page (Workspaces::CredentialsController) in a browser:
# its owner saves a key and sees it saved, shown only by its end, and a member
# who doesn't own the workspace finds no such page. The key is made up, and
# the gateway a key is saved to is a stub, at a public address, that answers an
# empty message as one does (Credential#gateway_refusal).
class WorkspaceCredentialsTest < ApplicationSystemTestCase
  include AgentTestHelper

  KEY = "sk-ant-test-made-up-for-tests-0000".freeze

  setup do
    install_sidecar_settings
    @previous_resolver = McpServer::Address.resolver
    McpServer::Address.resolver = ->(_host) { [ "93.184.216.34" ] }
    stub_request(:get, "https://gateway.example.test/v1/models").to_return(status: 404)
    stub_request(:post, "https://gateway.example.test/v1/messages")
      .to_return(status: 200, headers: { "Content-Type" => "application/json" }, body: { id: "msg_1", type: "message", model: "bedrock/claude-opus-5-6", content: [ { type: "text", text: "ok" } ] }.to_json)
  end
  teardown do
    McpServer::Address.resolver = @previous_resolver
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "the owner saves a Claude API key and sees it saved, its secret not shown back" do
    sign_in_via_ajent(subject: "owner", email: "owner@example.com", name: "Owner")
    workspace = Workspace.make(name: "Pilot", owner: User.find_by!(oidc_sub: "owner")) # tenancy-ok: the person this test signed in

    visit workspace_credentials_path(workspace)
    assert_selector "#credentials", text: /none yet/i
    select "Claude API key", from: "What you’re adding"
    fill_in "Token or key", with: KEY
    click_on "Save"

    assert_current_path workspace_credentials_path(workspace)
    assert_selector "#credentials .ui-row", text: /Claude API key\s+ends in 0000/i
    assert_equal KEY, workspace.credentials.sole.key
    assert_no_text KEY
    assert_not_includes page.html, KEY
  end

  test "on the phone, the way back is green and a wrong-prefix error keeps its prefix on one line" do
    sign_in_via_ajent(subject: "owner", email: "owner@example.com", name: "Owner")
    workspace = Workspace.make(name: "Pilot", owner: User.find_by!(oidc_sub: "owner")) # tenancy-ok: the person this test signed in
    page.current_window.resize_to(390, 844)

    with_setting(:app, :paperwork_look, true) do
      visit workspace_credentials_path(workspace)
      assert_equal "rgb(31, 61, 47)", page.evaluate_script("getComputedStyle(document.querySelector('.app-header__back')).color")
      select "Claude plan (paid)", from: "What you’re adding"
      fill_in "Token or key", with: KEY
      click_on "Save"
      assert_selector ".field__error", text: "That doesn’t look like a Claude token. It starts with sk-ant-oat."
      assert_equal "nowrap", page.evaluate_script("getComputedStyle(document.querySelector('.field__error .nowrap')).whiteSpace")
    end
  end

  # The page a texted link opens (Agent::BasicPlan.link), as a phone and a desktop show it.
  [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
    test "at #{width}px the owner pastes a gateway's address and key, nothing runs off the screen, and it's saved" do
      sign_in_via_ajent(subject: "owner", email: "owner@example.com", name: "Owner")
      workspace = Workspace.make(name: "Pilot", owner: User.find_by!(oidc_sub: "owner")) # tenancy-ok: the person this test signed in
      page.current_window.resize_to(width, height)

      visit workspace_credentials_path(workspace)
      # A Claude plan or key asks for no address; a gateway's key is no Claude token.
      assert_no_field "Gateway address"
      assert_text "How to get your Claude token"
      assert_fits(width, "#credential_kind", "#credential_secret")
      save_screenshot("tmp/screenshots/models-#{width}-empty.png")
      select "Gateway", from: "What you’re adding"
      assert_field "Gateway address"
      assert_no_text "How to get your Claude token"
      assert_not page.find_field("Token or key")[:placeholder].to_s.start_with?("sk-ant-"), "a gateway's key is no Claude token"
      assert_fits(width, "#credential_base_url", "#credential_base_url_hint")
      fill_in "Gateway address", with: "https://gateway.example.test"
      fill_in "Token or key", with: "gw-made-up-key-1234"
      save_screenshot("tmp/screenshots/models-#{width}-filled.png")
      click_on "Save"

      assert_selector "#credentials .ui-row", text: /Gateway\s+ends in 1234/
      assert_fits(width, "#credentials .ui-row")
      save_screenshot("tmp/screenshots/models-#{width}-saved.png")
      assert_equal "https://gateway.example.test", workspace.credentials.sole.base_url

      select "Gateway", from: "What you’re adding"
      fill_in "Gateway address", with: "https://localhost./"
      fill_in "Token or key", with: "gw-made-up-key-5678"
      click_on "Save"
      assert_selector ".field__error", text: "That doesn’t look like a gateway address. It starts with https:// and names the gateway."
      assert_fits(width, ".field__error")
      assert_field "Gateway address", visible: true
      save_screenshot("tmp/screenshots/models-#{width}-refused.png")
    end
  end

  test "at 390px after saving, the Saved toast does not cover the Save button" do
    sign_in_via_ajent(subject: "owner", email: "owner@example.com", name: "Owner")
    workspace = Workspace.make(name: "Pilot", owner: User.find_by!(oidc_sub: "owner")) # tenancy-ok: the person this test signed in
    page.current_window.resize_to(390, 844)

    visit workspace_credentials_path(workspace)
    select "Gateway", from: "What you’re adding"
    fill_in "Gateway address", with: "https://gateway.example.test"
    fill_in "Token or key", with: "gw-made-up-key-1234"
    click_on "Save"

    assert_selector ".toasts .flash[role=status]", text: /Saved\./
    select "Gateway", from: "What you’re adding"
    hit = page.evaluate_script(<<~JS)
      (() => {
        const save = document.querySelector("input[type=submit][value=Save]")
        save.scrollIntoView({ block: "end" })
        const r = save.getBoundingClientRect()
        const top = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2)
        return top === save ? "Save" : (top?.outerHTML?.slice(0, 120) || "none")
      })()
    JS
    assert_equal "Save", hit, "the fixed bottom toast covers Save"
  end

  [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
    test "at #{width}px an admin reaches Models -> Add your own gateway, saves a bare host, sees fetched models in the picker, with no console or CSP errors" do
      with_setting(:access, :admins, [ "admin@example.com" ]) do
        sign_in_via_ajent(subject: "admin-#{width}", email: "admin@example.com", name: "Admin")
        admin = User.find_by!(oidc_sub: "admin-#{width}") # tenancy-ok: the person this test signed in
        workspace = admin.personal_workspace
        agent = admin.agents.sole
        page.current_window.resize_to(width, height)

        previous_resolver = McpServer::Address.resolver
        McpServer::Address.resolver = ->(_host) { [ "93.184.216.34" ] }
        sidecar_stubs = %w[ anthropic openai-codex openai-chatgpt google-ai-ultra anthropic-api ].map do |provider|
          stub_request(:get, "#{SIDECAR}/v1/subscriptions/#{provider}")
            .to_return(body: { connected: false, configured: true, version: 0, hint: nil, pending: nil, fallback: false }.to_json)
        end
        sidecar_stubs << stub_request(:get, "#{SIDECAR}/v1/models")
          .to_return(body: { models: [ { id: "anthropic/claude-sonnet-5-5", name: "Claude Sonnet 5.5", thinkingLevels: %w[ medium high ] } ], signedIn: [] }.to_json)
        stub = stub_request(:get, "https://gateway.example.test/v1/models")
          .with(headers: { "Apikey" => "gw-made-up-key-1234" })
          .to_return(status: 200, headers: { "Content-Type" => "application/json" },
            body: { data: [ { id: "bedrock/claude-sonnet-5-5" }, { id: "custom/claude-opus-4-6" } ] }.to_json)
        begin
          visit settings_path
          install_csp_probe
          click_on "Models"
          assert_current_path subscriptions_path
          click_on "Add your own gateway"
          assert_current_path workspace_credentials_path(workspace)
          install_csp_probe

          select "Gateway", from: "What you’re adding"
          fill_in "Gateway address", with: "gateway.example.test"
          fill_in "Token or key", with: "gw-made-up-key-1234"
          click_on "Save"

          assert_selector "#credentials .ui-row", text: /Gateway\s+ends in 1234/
          assert_fits(width, "#credentials .ui-row")
          credential = workspace.credentials.find_by!(kind: "gateway")
          assert_equal "https://gateway.example.test", credential.base_url
          assert_equal %w[ bedrock/claude-sonnet-5-5 custom/claude-opus-4-6 ], credential.gateway_model_ids
          assert_no_browser_errors

          visit agent_path(agent)
          install_csp_probe
          assert_selector "#agent_model option[value='own-gateway/bedrock/claude-sonnet-5-5']"
          assert_selector "#agent_model option[value='own-gateway/custom/claude-opus-4-6']"
          assert_no_browser_errors

          # Garbage in Gateway address submits to Rails and renders the server-side error (no silent HTML5 block).
          visit workspace_credentials_path(workspace)
          select "Gateway", from: "What you’re adding"
          fill_in "Gateway address", with: "not a gateway"
          fill_in "Token or key", with: "gw-made-up-key-5678"
          click_on "Save"
          assert_selector ".field__error", text: "That doesn’t look like a gateway address. It starts with https:// and names the gateway."
          assert_no_browser_errors(allow_422: true)
        ensure
          remove_request_stub(stub)
          sidecar_stubs.each { remove_request_stub(it) }
          McpServer::Address.resolver = previous_resolver
        end
      end
    end
  end

  test "a member who doesn't own the workspace finds its Models page not on file" do
    workspace = Workspace.make(name: "Pilot", owner: create_user(name: "Owner"))
    workspace.credentials.create!(kind: "anthropic_key", name: "Claude API key", secret: { "key" => KEY })
    sign_in_via_ajent(subject: "member", email: "member@example.com", name: "Member")
    workspace.memberships.create!(user: User.find_by!(oidc_sub: "member"), role: "member") # tenancy-ok: the person this test signed in

    assert_not_found workspace_credentials_path(workspace)
    assert_no_text(/Claude API key/i)
    assert_not_includes page.html, KEY
  end

  private
    # The page a person is shown, not the developer's exception page the test server would show.
    def assert_not_found(path)
      env = Rails.application.env_config
      detailed, env["action_dispatch.show_detailed_exceptions"] = env["action_dispatch.show_detailed_exceptions"], false
      visit path
      assert_title(/Not on file/)
    ensure
      env["action_dispatch.show_detailed_exceptions"] = detailed
    end

    # No sideways scroll, and each element whole inside the window.
    def assert_fits(width, *selectors)
      assert_operator page.evaluate_script("document.documentElement.scrollWidth"), :<=, width, "the page scrolls sideways at #{width}px"
      selectors.each do |selector|
        box = page.evaluate_script("(() => { const r = document.querySelector(#{selector.to_json}).getBoundingClientRect(); return [r.left, r.right, r.width] })()")
        assert box[0] >= 0 && box[1] <= width && box[2].positive?, "#{selector} at #{width}px: #{box.inspect}"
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

    def assert_no_browser_errors(allow_422: false)
      csp = page.evaluate_script("window.__cspViolations || []")
      assert_empty csp, "CSP violations: #{csp.inspect}"
      severe = page.driver.browser.logs.get(:browser).select { it.level == "SEVERE" }.map(&:message)
      severe.reject! { it.include?("/credentials") && it.include?("422") } if allow_422
      assert_empty severe, "browser console errors: #{severe.inspect}"
    end
end
