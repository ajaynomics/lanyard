require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Optional connections on /setup (setups/_connections, Workspaces::CredentialsController):
# Google (combined bundle when present, else the starter's Gmail link) and the workspace's
# own AI (Claude sign-in, Claude API key, or gateway), without waiting for or calling the
# computer or sidecar, and with return_to restricted strictly to setup_path.
class SetupConnectionsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  CLAUDE_KEY = "sk-ant-api03-made-up-for-setup-test-wxyz".freeze
  CLAUDE_SIGN_IN = "sk-ant-oat01-made-up-for-setup-test-abcd".freeze
  GATEWAY_KEY = "gw-made-up-setup-key-4321".freeze
  OPENAI_KEY = "sk-proj-made-up-for-setup-test-0123".freeze
  CLAUDE = "anthropic/claude-opus-5-5".freeze
  MODELS = "https://gateway.example.test/v1/models".freeze
  MESSAGES = "https://gateway.example.test/v1/messages".freeze
  GOOGLE_TOKEN = "https://oauth2.googleapis.com/token".freeze
  LEAD_LINE = "Your assistant uses these to work for you. You can disconnect any time.".freeze

  setup do
    install_sidecar_settings
    @apps = Rails.application.config.x.connectors[:apps]
    Rails.application.config.x.connectors[:apps] = { google: { client_id: "install-client", client_secret: "synthetic-install-secret" } }
    host! "localhost"
  end

  teardown do
    OmniAuth.config.mock_auth[:ajent] = nil
    Rails.application.config.x.connectors[:apps] = @apps
    remove_sidecar_settings
  end

  test "setup connections renders Google and collapsed Own AI with all offered kinds while boxd computer is setting up, with no Slack and no sidecar calls" do
    with_boxd_sign_up do |person, workspace, starter|
      assert starter.computer.boxd?
      assert starter.conversation.setting_up?
      connect = Agent::GmailConnect.link(starter)
      assert connect.present?

      html = with_setting(:app, :google_unverified, true) do
        render_connections(person, agent: starter, workspace: workspace, connect: connect)
      end
      doc = Nokogiri::HTML.fragment(html)

      assert_includes doc.text, LEAD_LINE
      assert_no_match(/Slack/i, doc.text)
      assert_equal 1, doc.text.scan("AI gateway").size, "named once, in the heading below"

      google_form = doc.at_css("#setup_google form[method=post]")
      assert google_form, "Google section has a POST form"
      assert_equal "false", google_form["data-turbo"]
      assert_match(/During early access, Google will warn/, doc.at_css("#setup_google").text)

      if Rails.application.routes.url_helpers.method_defined?(:google_bundle_sign_in_path)
        assert_equal google_bundle_sign_in_path(workspace_id: workspace.id), google_form["action"]
        post google_form["action"]
        assert_response :redirect
      else
        assert_match %r{\A/connect/google/[^/]+\z}, URI(google_form["action"]).path
        post URI(google_form["action"]).path, headers: { "Sec-Fetch-Site" => "same-origin" }
        assert_response :see_other
      end
      assert_equal "accounts.google.com", URI(response.location).host

      details = doc.at_css("details#setup_ai")
      assert details, "Own AI section is a disclosure with id=setup_ai"
      assert_nil details["open"], "Own AI starts collapsed when nothing is saved and there is no alert"
      assert_equal "Use your own Claude plan or AI gateway", details.at_css("summary")&.text&.strip

      ai_form = details.at_css("form[action='#{workspace_credentials_path(workspace)}']")
      assert ai_form, "Own AI posts to workspace_credentials_path"
      assert_equal setup_path, ai_form.at_css("input[type=hidden][name=return_to]")&.[]("value")

      kinds = ai_form.css("select[name='credential[kind]'] option").map { it["value"] }
      assert_equal Workspaces::CredentialsController::OFFERED, kinds
      assert_equal %w[ claude_sub anthropic_key gateway ], kinds

      base_url_input = ai_form.at_css("input[name='credential[base_url]']")
      assert base_url_input, "gateway address input is present"
      assert_empty base_url_input["value"].to_s, "gateway base URL starts empty"

      # Rendering via controller ivars (without explicit locals) works the same way.
      ivar_doc = Nokogiri::HTML.fragment(render_connections_with_assigns(person, agent: starter, workspace: workspace, connect: connect))
      assert_includes ivar_doc.text, LEAD_LINE
      assert ivar_doc.at_css("details#setup_ai form[action='#{workspace_credentials_path(workspace)}']")

      # Real GET /setup renders the connections section using Workspace#owned_by?.
      get setup_path
      assert_response :success
      assert_select "#setup_connections #setup_google"
      assert_select "#setup_connections details#setup_ai form[action=?]", workspace_credentials_path(workspace)
    end
  end

  test "saving Claude API key, Claude subscription, and gateway from setup returns to /setup, shows saved hints, and makes each credential available for chat" do
    with_boxd_sign_up do |person, workspace, starter|
      starter.update_column(:model, CLAUDE)
      assert starter.conversation.setting_up?

      post workspace_credentials_path(workspace), params: {
        return_to: setup_path,
        credential: { kind: "anthropic_key", secret: CLAUDE_KEY }
      }
      assert_response :see_other
      assert_redirected_to setup_path
      assert_equal Credential.new(kind: "anthropic_key").saved, flash[:notice]
      assert_equal({ "kind" => "anthropic_key", "key" => CLAUDE_KEY }, ask(starter, gateway: false, model: CLAUDE)["modelCredential"])

      html = render_connections(person, agent: starter, workspace: workspace, connect: Agent::GmailConnect.link(starter))
      doc = Nokogiri::HTML.fragment(html)
      assert doc.at_css("details#setup_ai[open]"), "Own AI opens once a credential is saved"
      assert_match(/Claude API key.*ends in wxyz/m, doc.at_css("#setup_credentials")&.text.to_s)
      assert_not_includes html, CLAUDE_KEY

      post workspace_credentials_path(workspace), params: {
        return_to: setup_path,
        credential: { kind: "claude_sub", secret: CLAUDE_SIGN_IN }
      }
      assert_response :see_other
      assert_redirected_to setup_path
      assert_equal Credential.new(kind: "claude_sub").saved, flash[:notice]
      assert_equal({ "kind" => "claude_sub", "key" => CLAUDE_SIGN_IN }, ask(starter, gateway: false, model: CLAUDE)["modelCredential"])

      answering_gateway do
        post workspace_credentials_path(workspace), params: {
          return_to: setup_path,
          credential: { kind: "gateway", base_url: "https://gateway.example.test", secret: GATEWAY_KEY }
        }
      end
      assert_response :see_other
      assert_redirected_to setup_path
      assert_equal "Saved. Your assistants now run on Claude Opus 5.5 through your gateway, from the next message.", flash[:notice]
      assert workspace.reload.gateway_only?
      assert_equal "own-gateway/bedrock/claude-opus-5-5", starter.reload.model
      assert_equal({ "kind" => "gateway", "key" => GATEWAY_KEY, "baseUrl" => "https://gateway.example.test" },
        ask(starter, gateway: false, model: starter.model)["modelCredential"])

      html = render_connections(person, agent: starter, workspace: workspace, connect: Agent::GmailConnect.link(starter))
      assert_match(/Gateway.*ends in 4321/m, Nokogiri::HTML.fragment(html).at_css("#setup_credentials")&.text.to_s)
      assert_not_includes html, GATEWAY_KEY
      assert_not_includes html, CLAUDE_SIGN_IN
      assert starter.conversation.reload.setting_up?, "computer never had to finish starting"

      gateway = workspace.credentials.find_by!(kind: "gateway")
      delete workspace_credential_path(workspace, gateway), params: { return_to: setup_path }
      assert_response :see_other
      assert_redirected_to setup_path
      assert_equal "Removed your gateway. Your assistants now run on Acorn’s AI again, from the next message.", flash[:notice]
      assert_not workspace.reload.gateway_only?
      assert_not workspace.credentials.exists?(kind: "gateway")
    end
  end

  test "invalid credential or refused gateway from setup redirects to /setup#setup_ai with alert and never leaks the key" do
    with_boxd_sign_up do |_person, workspace, starter|
      assert starter.conversation.setting_up?

      post workspace_credentials_path(workspace), params: {
        return_to: setup_path,
        credential: { kind: "anthropic_key", secret: OPENAI_KEY }
      }
      assert_response :see_other
      assert_redirected_to setup_path(anchor: "setup_ai")
      assert_equal "That doesn’t look like a Claude API key. It starts with sk-ant-.", flash[:alert]
      assert_not_includes flash[:alert], OPENAI_KEY
      assert_empty workspace.credentials

      gateway_lists(404)
      gateway_answers(401)
      on_public_address do
        post workspace_credentials_path(workspace), params: {
          return_to: setup_path,
          credential: { kind: "gateway", base_url: "https://gateway.example.test", secret: GATEWAY_KEY }
        }
      end
      assert_response :see_other
      assert_redirected_to setup_path(anchor: "setup_ai")
      assert_equal Credential.gateway_refused, flash[:alert]
      assert_not_includes flash[:alert], GATEWAY_KEY
      assert_empty workspace.credentials
    end
  end

  test "open-redirect attempts in return_to are ignored on save, error, and delete" do
    with_boxd_sign_up do |_person, workspace, _starter|
      bad_targets = [
        "https://evil.example",
        "https://evil.example/setup",
        "//evil.example/setup",
        "/setup?next=https://evil.example",
        "/setup/extra",
        "javascript:alert(1)"
      ]

      bad_targets.each do |target|
        post workspace_credentials_path(workspace), params: {
          return_to: target,
          credential: { kind: "anthropic_key", secret: CLAUDE_KEY }
        }
        assert_redirected_to workspace_credentials_path(workspace), "save must ignore return_to=#{target.inspect}"
        assert_not_equal "evil.example", URI(response.location).host

        post workspace_credentials_path(workspace), params: {
          return_to: target,
          credential: { kind: "anthropic_key", secret: OPENAI_KEY }
        }
        assert_response :unprocessable_entity, "error must ignore return_to=#{target.inspect}"
      end

      saved = workspace.credentials.sole
      delete workspace_credential_path(workspace, saved), params: { return_to: "https://evil.example" }
      assert_redirected_to workspace_credentials_path(workspace)
      assert_not_equal "evil.example", URI(response.location).host
    end
  end

  test "a member who does not own the workspace sees no Own AI form and cannot save with return_to" do
    with_boxd_sign_up do |_owner, workspace, starter|
      sign_in_via_ajent(subject: "sub-setup-member", email: "setup.member@example.test", name: "Setup Member")
      member = User.find_by!(oidc_sub: "sub-setup-member") # tenancy-ok: test reads the person it signed in
      workspace.memberships.create!(user: member, role: "member")

      html = render_connections(member, agent: starter, workspace: workspace, connect: nil)
      assert_nil Nokogiri::HTML.fragment(html).at_css("#setup_ai")

      post workspace_credentials_path(workspace), params: {
        return_to: setup_path,
        credential: { kind: "anthropic_key", secret: CLAUDE_KEY }
      }
      assert_response :not_found
      assert_empty workspace.credentials
    end
  end

  test "starting Google bundle from /setup returns to /setup showing connected Google services with no Name box" do
    with_boxd_sign_up do |person, workspace, starter|
      html = render_connections(person, agent: starter, workspace: workspace, connect: Agent::GmailConnect.link(starter))
      doc = Nokogiri::HTML.fragment(html)
      google_form = doc.at_css("#setup_google form[method=post]")
      assert_equal google_bundle_sign_in_path(workspace_id: workspace.id), google_form["action"]
      assert_equal setup_path, google_form.at_css("input[type=hidden][name=return_to]")&.[]("value")

      query = start_google_bundle(workspace, return_to: setup_path)
      assert_equal true, session[McpServer::GoogleBundle::SESSION_KEY]["return_to_setup"]
      stub_google_token(:gmail, :calendar)
      come_back_from_google(query)

      assert_redirected_to setup_path
      assert_equal "Signed in to Google for gmail and calendar. Listing their tools…", flash[:notice]

      partial = Nokogiri::HTML.fragment(render_connections(person, agent: starter, workspace: workspace, connect: Agent::GmailConnect.link(starter)))
      assert_match(/Connected:.*Gmail and Google Calendar/, partial.at_css("#setup_google").text)
      assert_nil partial.at_css("#setup_google input[name*='name']"), "no Name box on /setup"
      assert partial.at_css("#setup_google button"), "partial grant still offers Connect Google for remaining services"

      # Granting all three returns to /setup and marks Gmail, Google Calendar, and Google Drive connected.
      all_query = start_google_bundle(workspace, return_to: setup_path)
      stub_google_token(:gmail, :calendar, :drive)
      come_back_from_google(all_query)
      assert_redirected_to setup_path

      full = Nokogiri::HTML.fragment(render_connections(person, agent: starter, workspace: workspace, connect: Agent::GmailConnect.link(starter)))
      assert_match(/Connected:.*Gmail, Google Calendar, and Google Drive/, full.at_css("#setup_google").text)
      assert_nil full.at_css("#setup_google input[name*='name']"), "no Name box on /setup"
    end
  end

  test "refused, cancelled, or unreachable Google bundle started from /setup returns to /setup with the existing alert" do
    with_boxd_sign_up do |_person, workspace, _starter|
      cancelled = start_google_bundle(workspace, return_to: setup_path)
      get "/connectors/callback", params: { state: cancelled.fetch("state"), error: "access_denied" }
      assert_redirected_to setup_path
      assert_equal McpServer::GoogleBundle::CANCELLED, flash[:alert]
      assert_empty workspace.mcp_servers.global

      failed = start_google_bundle(workspace, return_to: setup_path)
      stub_request(:post, GOOGLE_TOKEN).to_return(status: 400, body: { error: "invalid_grant" }.to_json)
      come_back_from_google(failed)
      assert_redirected_to setup_path
      assert_equal McpServer::GoogleBundle::FAILED, flash[:alert]

      Rails.application.config.x.connectors[:apps] = {}
      post google_bundle_sign_in_path, params: { workspace_id: workspace.id, return_to: setup_path }
      assert_response :see_other
      assert_redirected_to setup_path
      assert_equal McpServer::GoogleBundle::UNAVAILABLE, flash[:alert]
    end
  end

  test "Google bundle started from Connections still returns to workspace connectors on success and refusal" do
    with_boxd_sign_up do |_person, workspace, _starter|
      ok_query = start_google_bundle(workspace)
      assert_not session[McpServer::GoogleBundle::SESSION_KEY]["return_to_setup"]
      stub_google_token(:gmail, :calendar, :drive)
      come_back_from_google(ok_query)
      assert_redirected_to workspace_connectors_path(workspace)

      denied = start_google_bundle(workspace)
      get "/connectors/callback", params: { state: denied.fetch("state"), error: "access_denied" }
      assert_redirected_to workspace_connectors_path(workspace)
      assert_equal McpServer::GoogleBundle::CANCELLED, flash[:alert]
    end
  end

  test "Google bundle ignores non-/setup return_to values (no open redirect)" do
    with_boxd_sign_up do |_person, workspace, _starter|
      bad_targets = [
        "https://evil.example",
        "https://evil.example/setup",
        "//evil.example/setup",
        "/setup?next=https://evil.example",
        "/setup/extra",
        "javascript:alert(1)"
      ]

      bad_targets.each do |target|
        query = start_google_bundle(workspace, return_to: target)
        assert_equal false, session[McpServer::GoogleBundle::SESSION_KEY]["return_to_setup"],
          "must ignore return_to=#{target.inspect}"
        assert_not_includes session[McpServer::GoogleBundle::SESSION_KEY].values, target
        get "/connectors/callback", params: { state: query.fetch("state"), error: "access_denied" }
        assert_redirected_to workspace_connectors_path(workspace)
        assert_not_equal "evil.example", URI(response.location).host
      end

      Rails.application.config.x.connectors[:apps] = {}
      post google_bundle_sign_in_path, params: { workspace_id: workspace.id, return_to: "https://evil.example" }
      assert_redirected_to workspace_connectors_path(workspace)
      assert_not_equal "evil.example", URI(response.location).host
    end
  end

  private
    def start_google_bundle(workspace, return_to: nil)
      params = { workspace_id: workspace.id }
      params[:return_to] = return_to if return_to
      post google_bundle_sign_in_path, params: params
      google = URI(response.location)
      assert_equal "https", google.scheme
      assert_equal "accounts.google.com", google.host
      URI.decode_www_form(google.query).to_h
    end

    def stub_google_token(*kinds)
      scopes = kinds.flat_map { McpServer.gallery_attributes(it)[:oauth_scope].split }.join(" ")
      stub_request(:post, GOOGLE_TOKEN).to_return(
        headers: { "Content-Type" => "application/json" },
        body: { access_token: "synthetic-access", refresh_token: "synthetic-refresh",
          expires_in: 3600, token_type: "Bearer", scope: scopes }.to_json
      )
    end

    def come_back_from_google(query)
      get "/connectors/callback", params: { state: query.fetch("state"), code: "synthetic-google-code", iss: "https://accounts.google.com" }
    end

    def with_boxd_sign_up
      with_setting(:pi_durable, :computers, %w[ sprites boxd ]) do
        with_setting(:pi_durable, :self_serve_boxd, true) do
          with_setting(:app, :starter_computer, "boxd") do
            sign_in_via_ajent(subject: "sub-setup-owner", email: "setup.owner@example.test", name: "Setup Owner", ordinary: false)
            claim_username("setupowner")
            person = User.find_by!(oidc_sub: "sub-setup-owner") # tenancy-ok: test reads the person it signed in
            starter = person.starter
            yield person, starter.workspace, starter
          end
        end
      end
    end

    def render_connections(user, agent:, workspace:, connect:)
      Current.set(user: user) do
        ApplicationController.render(partial: "setups/connections", locals: { agent: agent, workspace: workspace, connect: connect })
      end
    end

    def render_connections_with_assigns(user, agent:, workspace:, connect:)
      Current.set(user: user) do
        ApplicationController.render(partial: "setups/connections", assigns: { agent: agent, workspace: workspace, connect: connect })
      end
    end

    def answering_gateway(&)
      gateway_lists(404)
      gateway_answers(200)
      on_public_address(&)
    end

    def gateway_lists(status, body: { error: "not found" }.to_json)
      stub_request(:get, MODELS).to_return(status: status, headers: { "Content-Type" => "application/json" }, body: body)
    end

    def gateway_answers(status, body: { id: "msg_1", type: "message", model: "bedrock/claude-opus-5-5", content: [ { type: "text", text: "ok" } ] }.to_json)
      stub_request(:post, MESSAGES).to_return(status: status, headers: { "Content-Type" => "application/json" }, body: body)
    end

    def on_public_address(resolver = ->(_host) { [ "93.184.216.34" ] })
      previous = McpServer::Address.resolver
      McpServer::Address.resolver = resolver
      yield
    ensure
      McpServer::Address.resolver = previous
    end

    def ask(agent, **grants)
      sidecar = open_session
      sidecar.post "http://127.0.0.1/agent/accesses", params: { actorId: agent.user_id.to_s, workspaceId: agent.id.to_s, **grants }, headers: rails_bearer, as: :json
      assert_equal 200, sidecar.response.status
      sidecar.response.parsed_body
    end
end
