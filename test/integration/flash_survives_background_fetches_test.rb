require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/fake_ajent"

# The session cookie lasts 30 days from the last visit (expire_after in
# config/initializers/session_store.rb), so Rack::Session re-emits Set-Cookie
# for every response unless the request skips the session. A background fetch
# the browser starts before a form POST returns (a service-worker update check,
# manifest, icon, health check, path configuration, attachment, Hotwire Native
# navigation signal, or Turbo/browser link prefetch) carries the pre-POST
# session cookie with no flash; if its response re-sends that stale session
# cookie after the POST's 303 sets the flash, it wipes the flash before the
# redirected page loads. And a prefetch arriving after the POST must neither
# render nor spend the pending flash.
class FlashSurvivesBackgroundFetchesTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  SESSION_KEY = Rails.application.config.session_options[:key]
  CLAUDE_TOKEN = "sk-ant-oat01-made-up-plan-token-for-tests-only-q7r8".freeze

  setup do
    sign_in_via_ajent
    claim_username
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the person signed in above
    @workspace = @user.personal_workspace
    @workspace.update!(self_serve: true)
  end

  teardown do
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "a concurrent /service-worker update check does not overwrite a redirect's flash" do
    assert_flash_survives_concurrent_get pwa_service_worker_path
  end

  test "a concurrent /manifest.json fetch does not overwrite a redirect's flash" do
    assert_flash_survives_concurrent_get pwa_manifest_path(format: :json)
  end

  test "a concurrent icon fetch does not overwrite a redirect's flash" do
    assert_flash_survives_concurrent_get icon_path("favicon", format: :svg)
  end

  test "a concurrent /up health check does not overwrite a redirect's flash" do
    assert_flash_survives_concurrent_get rails_health_check_path
  end

  test "a concurrent Hotwire Native path configuration fetch does not overwrite a redirect's flash" do
    assert_flash_survives_concurrent_get configuration_path("ios_v1")
  end

  test "a concurrent Hotwire Native navigation signal does not overwrite a redirect's flash" do
    assert_flash_survives_concurrent_get turbo_refresh_historical_location_path
  end

  test "a concurrent Turbo link prefetch does not overwrite a redirect's flash" do
    assert_flash_survives_concurrent_get approvals_path, headers: { "X-Sec-Purpose" => "prefetch" }
  end

  test "a concurrent browser speculation prefetch does not overwrite a redirect's flash" do
    assert_flash_survives_concurrent_get approvals_path, headers: { "Sec-Purpose" => "prefetch" }
  end

  test "a Turbo link prefetch after an answer neither renders nor spends the pending flash" do
    install_sidecar_settings
    stub_request(:post, %r{#{SIDECAR}/v1/conversations/\d+/wakes}).to_return(status: 200, body: { rung: true }.to_json)
    conversation = create_conversation(@user.agents.sole)
    invocation = conversation.invocations.create!(task_id: "7", call_id: "call_1", tool_name: "forget_note",
      arguments: { "key" => "trip" }, digest: "d", state: "awaiting_person", expires_at: 1.hour.from_now)
    app = { "HTTP_USER_AGENT" => "Hotwire Native iOS; Turbo Native iOS; bridge-components: []" }

    post conversation_invocation_approval_path(conversation, invocation),
      params: { decision: "deny", from: "approvals" }, headers: app
    assert_redirected_to turbo_refresh_historical_location_url

    get approval_path(invocation), headers: app.merge("X-Sec-Purpose" => "prefetch")
    assert_response :success
    assert_select "#flash .flash", count: 0
    refute Array(response.headers["Set-Cookie"]).any? { it.start_with?("#{SESSION_KEY}=") },
      "a prefetch must not re-emit #{SESSION_KEY} or spend a pending flash"

    get turbo_refresh_historical_location_path, headers: app
    assert_response :success
    refute Array(response.headers["Set-Cookie"]).any? { it.start_with?("#{SESSION_KEY}=") },
      "#{turbo_refresh_historical_location_path} must not re-emit #{SESSION_KEY}"

    get approvals_path, headers: app
    assert_response :success
    assert_select "#flash .flash", text: /Denied\./
  ensure
    remove_sidecar_settings
  end

  test "a Turbo link prefetch neither renders nor spends settings flash[:saved]" do
    patch settings_account_path, params: { user: { name: "Renamed" } }
    assert_redirected_to settings_account_path

    get settings_account_path, headers: { "X-Sec-Purpose" => "prefetch" }
    assert_response :success
    assert_select "#settings_saved span", count: 0
    refute Array(response.headers["Set-Cookie"]).any? { it.start_with?("#{SESSION_KEY}=") },
      "a prefetch must not re-emit #{SESSION_KEY} or spend flash[:saved]"

    get settings_account_path
    assert_response :success
    assert_select "#settings_saved span", text: "Saved"
  end

  test "a prefetch from a revoked user still ends their session and clears the session cookie" do
    with_setting(:access, :emails, [ "someone-else@example.test" ]) do
      get approvals_path, headers: { "X-Sec-Purpose" => "prefetch" }
      assert_redirected_to sign_in_path
      assert_empty @user.sessions.reload
      assert Array(response.headers["Set-Cookie"]).any? { it.start_with?("#{SESSION_KEY}=") },
        "ending a revoked session must clear #{SESSION_KEY} even on a prefetch"
    end
  end

  test "a POST carrying a prefetch header still writes the session and flash" do
    install_sidecar_settings
    stub_request(:post, %r{#{SIDECAR}/v1/conversations/\d+/wakes}).to_return(status: 200, body: { rung: true }.to_json)
    conversation = create_conversation(@user.agents.sole)
    invocation = conversation.invocations.create!(task_id: "7", call_id: "call_1", tool_name: "forget_note",
      arguments: { "key" => "trip" }, digest: "d", state: "awaiting_person", expires_at: 1.hour.from_now)

    post conversation_invocation_approval_path(conversation, invocation),
      params: { decision: "deny", from: "approvals" }, headers: { "X-Sec-Purpose" => "prefetch" }
    assert_redirected_to approvals_path
    assert Array(response.headers["Set-Cookie"]).any? { it.start_with?("#{SESSION_KEY}=") },
      "a POST must still write #{SESSION_KEY} even when it carries a prefetch header"

    follow_redirect!
    assert_select "#flash .flash", text: /Denied\./
  ensure
    remove_sidecar_settings
  end

  test "a GET sign-in callback carrying a forged prefetch header still stores workspace_id and clears return_to" do
    inviter = create_user(name: "Alice", email: "member@example.com")
    shared = Workspace.make(name: "Shared", owner: inviter)
    shared.invitations.create!(email: @user.email, inviter: inviter).approve(by: inviter)

    visitor = open_session
    visitor.get approvals_path
    visitor.assert_redirected_to sign_in_path
    assert_equal approvals_path, visitor.session[:return_to]

    mock_ajent_auth(subject: "42", email: @user.email, name: @user.name)
    visitor.get "/auth/ajent/callback", headers: { "X-Sec-Purpose" => "prefetch" }
    visitor.assert_redirected_to approvals_path
    assert Array(visitor.response.headers["Set-Cookie"]).any? { it.start_with?("#{SESSION_KEY}=") },
      "starting a session must still write #{SESSION_KEY} even on a GET callback with a prefetch header"

    visitor.get approvals_path
    visitor.assert_response :success
    assert_equal shared.id, visitor.session[:workspace_id]
    assert_nil visitor.session[:return_to]
  end

  test "a concurrent Active Storage picture fetch does not overwrite a redirect's flash" do
    conversation = create_conversation(@user.agents.sole)
    message = conversation.messages.create!(entry_key: "1", entry_id: 1, role: "user", content: "Look")
    message.images.attach(io: StringIO.new("\x89PNG\r\n\x1a\n"), filename: "pixel.png", content_type: "image/png")

    assert_flash_survives_concurrent_get rails_blob_path(message.images.first, disposition: :inline), status: :redirect
  end

  test "a fresh visitor who prefetches /sign_in can submit the sign-in form without a normal GET first" do
    ajent = FakeAjent.new
    stub_request(:any, FakeAjent::URLS).to_rack(ajent)
    test_mode, OmniAuth.config.test_mode = OmniAuth.config.test_mode, false
    forgery, ActionController::Base.allow_forgery_protection = ActionController::Base.allow_forgery_protection, true

    visitor = open_session
    visitor.get sign_in_path, headers: { "HTTPS" => "on", "X-Sec-Purpose" => "prefetch" }
    visitor.assert_response :success
    refute Array(visitor.response.headers["Set-Cookie"]).any? { it.start_with?("#{SESSION_KEY}=") },
      "a fresh prefetch of /sign_in must not emit #{SESSION_KEY}"

    token = visitor.css_select("form[action='#{ajent_auth_path}'] input[name='authenticity_token']").first&.[]("value")
    params = token ? { authenticity_token: token } : {}
    visitor.post ajent_auth_path, params: params,
      headers: { "HTTPS" => "on", "Sec-Fetch-Site" => "same-origin", "Origin" => "https://www.example.com" }
    visitor.assert_redirected_to %r{\Ahttps?://www\.example\.com/oidc/authorize\?}
  ensure
    ActionController::Base.allow_forgery_protection = forgery
    OmniAuth.config.test_mode = test_mode
  end

  test "a signed-out visit to an Active Storage picture still lands back on the picture after sign-in" do
    conversation = create_conversation(@user.agents.sole)
    message = conversation.messages.create!(entry_key: "1", entry_id: 1, role: "user", content: "Look")
    message.images.attach(io: StringIO.new("\x89PNG\r\n\x1a\n"), filename: "pixel.png", content_type: "image/png")
    blob_link = rails_blob_path(message.images.first, disposition: :inline)

    visitor = open_session
    visitor.get blob_link
    visitor.assert_redirected_to sign_in_path

    mock_ajent_auth(subject: "42", email: @user.email, name: @user.name)
    visitor.get "/auth/ajent/callback"
    visitor.assert_redirected_to blob_link
  end

  private
    # Simulates a background GET sent with the pre-POST cookies whose response
    # arrives after the POST's 303 sets the flash and before the browser follows
    # the redirect. Any Set-Cookie the background response emits is applied to
    # the browser's cookie jar, just as Chrome does.
    def assert_flash_survives_concurrent_get(background_path, status: :success, headers: {})
      get workspace_credentials_path(@workspace)
      assert_response :success
      pre_post_cookies = cookies.to_hash

      post workspace_credentials_path(@workspace), params: { credential: { kind: "claude_sub", secret: CLAUDE_TOKEN } }
      assert_redirected_to workspace_credentials_path(@workspace)

      concurrent = open_session
      pre_post_cookies.each { |name, value| concurrent.cookies[name] = value }
      concurrent.get background_path, headers: headers
      concurrent.assert_response status

      # Mirror the browser cookie jar: apply every cookie the concurrent response set.
      emitted = Array(concurrent.response.headers["Set-Cookie"])
      emitted.each do |header|
        pair = header.split(";", 2).first
        name, value = pair.split("=", 2)
        cookies[name] = CGI.unescape(value.to_s)
      end

      get workspace_credentials_path(@workspace)
      assert_response :success
      assert_select "#flash .flash", text: /Saved\. Your Claude plan now runs Claude models for your office, from the next message\. An assistant with its own Claude plan, key or gateway keeps that\./
      refute emitted.any? { it.start_with?("#{SESSION_KEY}=") },
        "#{background_path} must not re-emit #{SESSION_KEY} (would clobber an in-flight redirect's flash)"
    end
end
