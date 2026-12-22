require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class SubscriptionsControllerTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    # The page also shows the Claude API key (Subscriptions::KeysControllerTest).
    stub_request(:get, "#{SIDECAR}/v1/subscriptions/anthropic-api").to_return(body: { configured: true, connected: false, version: 0, hint: nil }.to_json)
    # ChatGPT borrowed from a lender: this server isn't set up for it unless a test says so.
    stub_request(:get, "#{SIDECAR}/v1/subscriptions/openai-chatgpt").to_return(status: 404, body: { error: "subscription_not_configured" }.to_json)
    # Google AI Ultra plan: default off unless a test stubs it otherwise.
    stub_status("google-ai-ultra")
  end
  teardown { remove_sidecar_settings }

  def status(**overrides)
    { connected: false, version: 3, expiresAt: nil, reconnectRequired: false, failure: nil, pending: nil, fallback: false }.merge(overrides)
  end

  def stub_status(provider, **overrides)
    stub_request(:get, "#{SIDECAR}/v1/subscriptions/#{provider}").with(headers: { "Authorization" => "Bearer #{SIDECAR_TOKEN}" })
      .to_return(body: status(**overrides).to_json)
  end

  test "the console shows both subscriptions, and nothing about it is cached" do
    stub_status("anthropic", connected: true, expiresAt: 1.day.from_now.iso8601)
    stub_status("openai-codex", version: 7)
    get subscriptions_path
    assert_response :success
    assert_select "#subscription_anthropic h2", "Claude subscription"
    assert_select "#subscription_anthropic .ui-status[data-kind=connected]", "Connected"
    assert_select "#subscription_openai_codex h2", "ChatGPT subscription"
    assert_select "#api_key_anthropic_api h2", "Claude API key"
    assert_select "#subscription_openai_codex .ui-status[data-kind=off]", "Off"
    assert_select "#subscription_google_ai_ultra h2", "Google AI Ultra plan"
    assert_select "#subscription_google_ai_ultra button", "Sign in with Google (AI Ultra)"
    assert_select "form[action=?] input[name=version][value=7]", subscription_login_path("openai-codex")
    assert_select "form[action=?] button", subscription_login_path("openai-codex"), text: "Connect ChatGPT"
    assert_equal "no-store", response.headers["Cache-Control"]
  end

  test "a server without a place for a grant says so for that subscription only" do
    stub_status("anthropic")
    stub_request(:get, "#{SIDECAR}/v1/subscriptions/openai-codex").to_return(status: 404, body: { error: "subscription_not_configured" }.to_json)
    get subscriptions_path
    assert_select "#subscription_openai_codex", /isn’t set up for a ChatGPT subscription/
    assert_select "form[action=?]", subscription_login_path("openai-codex"), count: 0
    assert_select "form[action=?]", subscription_login_path("anthropic")
  end

  # An install with no Google OAuth client (GOOGLE_AI_ULTRA_CLIENT_ID and _SECRET) offers no such plan.
  test "a server with no Google AI Ultra client says it isn't set up for the plan, and offers no sign-in" do
    stub_status("anthropic")
    stub_status("openai-codex")
    stub_request(:get, "#{SIDECAR}/v1/subscriptions/google-ai-ultra").to_return(status: 404, body: { error: "subscription_not_configured" }.to_json)
    get subscriptions_path
    assert_response :success
    assert_select "#subscription_google_ai_ultra", /This server isn’t set up for a Google AI Ultra plan\./
    assert_select "form[action=?]", subscription_login_path("google-ai-ultra"), count: 0
  end

  test "a sign-in saved for another name or vault scope says it can't be opened, and to sign in again" do
    stub_status("anthropic", version: 0, sealedElsewhere: true)
    stub_status("openai-codex")
    get subscriptions_path
    assert_select "#subscription_anthropic .ui-status[data-kind=attention]", "Needs sign-in"
    assert_select "#subscription_anthropic", /The saved sign-in can’t be opened.*Sign in again/m
    assert_select "#subscription_openai_codex .ui-status[data-kind=off]", "Off"
  end

  test "a borrowed ChatGPT sign-in takes ChatGPT's one row: whose it is, and no sign-in or sign-out here" do
    stub_status("anthropic")
    stub_request(:get, "#{SIDECAR}/v1/subscriptions/openai-codex").to_return(status: 404, body: { error: "subscription_not_configured" }.to_json)
    stub_status("openai-chatgpt", version: 0, connected: true, borrowed: true, lender: "pi agents")
    get subscriptions_path
    assert_select "h2", text: "ChatGPT subscription", count: 1
    assert_select "#subscription_openai_codex", 0
    assert_select "#subscription_openai_chatgpt .ui-status[data-kind=connected]", "Borrowed"
    assert_select "#subscription_openai_chatgpt", /Uses the sign-in of pi agents, which renews it.\s+Sign in or out there./
    assert_select "#subscription_openai_chatgpt form", count: 0

    stub_status("openai-chatgpt", version: 0, connected: false, borrowed: true, lender: "pi agents")
    get subscriptions_path
    assert_select "#subscription_openai_chatgpt .ui-status[data-kind=attention]", "Unavailable"

    stub_request(:get, "#{SIDECAR}/v1/subscriptions/openai-chatgpt").to_return(status: 404, body: { error: "subscription_not_configured" }.to_json)
    get subscriptions_path
    assert_select "h2", text: "ChatGPT subscription", count: 1
    assert_select "#subscription_openai_codex", /isn’t set up for a ChatGPT subscription/
  end

  test "a borrowed sign-in says whose it is, and offers no sign-in or sign-out of its own" do
    stub_status("anthropic", version: 0, connected: true, borrowed: true, lender: "acme")
    stub_status("openai-codex")
    get subscriptions_path
    assert_select "#subscription_anthropic .ui-status[data-kind=connected]", "Borrowed"
    assert_select "#subscription_anthropic", /Uses the sign-in of acme, which renews it.\s+Sign in or out there./
    assert_select "#subscription_anthropic form", count: 0

    stub_status("anthropic", version: 0, connected: false, borrowed: true, lender: "acme")
    get subscriptions_path
    assert_select "#subscription_anthropic .ui-status[data-kind=attention]", "Unavailable"
    assert_select "#subscription_anthropic", /can’t be reached or is signed out/
    assert_select "#subscription_anthropic form", count: 0
  end

  test "Claude's routes show in the install's order: which is in use, which is at its limit and until when" do
    reset = 2.hours.from_now.utc.change(usec: 0)
    stub_status("anthropic", version: 0, connected: true, borrowed: true, lender: "spare",
      routes: [ { name: "owner@example.test", state: "limited", fallback: false, resetAt: reset.iso8601 },
                { name: "spare", state: "active", fallback: true, resetAt: nil },
                { name: "third", state: "standby", fallback: false, resetAt: nil } ])
    stub_status("openai-codex")
    get subscriptions_path
    assert_equal %w[ owner@example.test spare third ], css_select("#subscription_anthropic [id^=claude_route_]").map { it["id"].delete_prefix("claude_route_") }
    assert_select "[id='claude_route_owner@example.test'] .ui-row__label", /\Aowner@example\.test\s/
    assert_select "[id='claude_route_owner@example.test'] .ui-status[data-kind=attention]", "Limited"
    assert_select "[id='claude_route_owner@example.test']", /At its usage limit, until #{Regexp.escape(I18n.l(reset, format: :short))} UTC/
    assert_select "#claude_route_spare .ui-status[data-kind=connected]", "In use, fallback"
    assert_select "#claude_route_third .ui-status[data-kind=off]", "Standby"

    stub_status("anthropic", version: 0, connected: true, borrowed: true, lender: "main",
      routes: [ { name: "main", state: "limited", fallback: false, resetAt: nil }, { name: "spare", state: "active", fallback: true, resetAt: nil } ])
    get subscriptions_path
    assert_select "#claude_route_main", /At its usage limit; tried again every so often/

    stub_status("anthropic", version: 0, connected: true, borrowed: true, lender: "main")
    get subscriptions_path
    assert_select "[id^=claude_route_]", count: 0
  end

  test "an unreachable sidecar is a sentence, not an error page" do
    stub_request(:get, %r{#{SIDECAR}/v1/subscriptions/}).to_timeout
    get subscriptions_path
    assert_redirected_to root_path
    assert_equal "The agent couldn’t be reached. Send your message again in a few minutes.", flash[:alert]
  end

  test "the Claude-only console's old address leads here" do
    get "/claude_subscription"
    assert_redirected_to "/subscriptions"
  end

  test "a sign-in waiting for its paste keeps its box when the page is opened again, without the link" do
    stub_status("anthropic", version: 4, pending: { id: "pending-1", expiresAt: 5.minutes.from_now.iso8601 })
    stub_status("openai-codex")
    get subscriptions_path
    assert_select "#subscription_anthropic input[name='login[id]'][value=pending-1]"
    assert_select "#subscription_anthropic input[name='login[version]'][value=4]"
    assert_select "a[href^='https://claude.ai']", count: 0
    assert_select "#subscription_anthropic button", "Start again"
  end

  test "a sign-in whose paste time has passed shows no box to paste into, only a fresh start" do
    stub_status("anthropic", version: 4, pending: { id: "pending-1", expiresAt: 1.minute.ago.iso8601 })
    stub_status("openai-codex")
    get subscriptions_path
    assert_select "#subscription_anthropic input[name='login[id]']", count: 0
    assert_select "#subscription_anthropic button", count: 1
    assert_select "#subscription_anthropic button", text: "Start again", count: 0
  end

  test "a sign-in link that isn't the provider's own sign-in page is never shown" do
    stub_status("openai-codex")
    [ "https://claude.ai.example.net/oauth/authorize?state=s", "https://auth.openai.com/oauth/authorize?state=s" ].each do |url|
      stub_status("anthropic", version: 4, pending: { id: "pending-1", expiresAt: 5.minutes.from_now.iso8601 }, authorizationUrl: url)
      get subscriptions_path
      assert_select "#subscription_anthropic input[name='login[id]'][value=pending-1]", true, url
      assert_select "#subscription_anthropic a[href=?]", url, count: 0
      assert_select "#subscription_anthropic button", "Start again"
    end
  end

  test "connecting Claude: a fresh link once, then the pasted code completes that sign-in" do
    stub_status("anthropic")
    stub_status("openai-codex")
    start = stub_request(:post, "#{SIDECAR}/v1/subscriptions/anthropic/start").with(body: { version: 3 })
      .to_return(body: status(version: 4, pending: { id: "pending-1", expiresAt: 10.minutes.from_now.iso8601 }, authorizationUrl: "https://claude.ai/oauth/authorize?state=s").to_json)
    post subscription_login_path("anthropic"), params: { version: 3 }
    assert_requested start
    assert_select "a[href=?][rel~=noreferrer]", "https://claude.ai/oauth/authorize?state=s"
    assert_select "#subscription_anthropic input[name='login[id]'][value=pending-1]"
    assert_select "#subscription_anthropic input[placeholder='code#state']"
    assert_equal "same-origin", response.headers["Referrer-Policy"]

    finish = stub_request(:post, "#{SIDECAR}/v1/subscriptions/anthropic/finish").with(body: { version: 4, id: "pending-1", code: "abc#s" })
      .to_return(body: status(connected: true, version: 5).to_json)
    patch subscription_login_path("anthropic"), params: { login: { version: 4, id: "pending-1", code: "abc#s" } }
    assert_requested finish
    assert_redirected_to subscriptions_path
    assert_match "Claude subscription", flash[:notice]
  end

  test "connecting ChatGPT: the owner is told to paste the localhost address, which goes to the sidecar as pasted" do
    stub_status("anthropic")
    stub_status("openai-codex")
    stub_request(:post, "#{SIDECAR}/v1/subscriptions/openai-codex/start").with(body: { version: 3 })
      .to_return(body: status(version: 4, pending: { id: "pending-2", expiresAt: 10.minutes.from_now.iso8601 },
        authorizationUrl: "https://auth.openai.com/oauth/authorize?state=s").to_json)
    post subscription_login_path("openai-codex"), params: { version: 3 }
    assert_select "#subscription_openai_codex a[href=?]", "https://auth.openai.com/oauth/authorize?state=s", text: "Open ChatGPT's sign-in page"
    assert_select "#subscription_openai_codex li", /copy the address your browser ends up on \(it starts with http:\/\/localhost:1455\) and paste it here/
    assert_select "#subscription_openai_codex label", "Address"

    pasted = "http://localhost:1455/auth/callback?code=c&state=s"
    finish = stub_request(:post, "#{SIDECAR}/v1/subscriptions/openai-codex/finish").with(body: { version: 4, id: "pending-2", code: pasted })
      .to_return(body: status(connected: true, version: 5).to_json)
    patch subscription_login_path("openai-codex"), params: { login: { version: 4, id: "pending-2", code: pasted } }
    assert_requested finish
    assert_match "ChatGPT subscription", flash[:notice]
  end

  test "connecting Google AI Ultra plan: shows pi's exact label, Unpaid Services terms, and 127.0.0.1 /oauth2callback paste" do
    stub_status("anthropic")
    stub_status("openai-codex")
    stub_request(:post, "#{SIDECAR}/v1/subscriptions/google-ai-ultra/start").with(body: { version: 3 })
      .to_return(body: status(version: 4, pending: { id: "pending-3", expiresAt: 10.minutes.from_now.iso8601 },
        authorizationUrl: "https://accounts.google.com/o/oauth2/v2/auth?state=s&nonce=n").to_json)
    post subscription_login_path("google-ai-ultra"), params: { version: 3 }
    assert_select "#subscription_google_ai_ultra a[href=?]", "https://accounts.google.com/o/oauth2/v2/auth?state=s&nonce=n", text: "Sign in with Google (AI Ultra)"
    assert_select "#subscription_google_ai_ultra a[href=?]", "https://ai.google.dev/gemini-api/terms#unpaid-services", text: "Unpaid Services terms"
    assert_select "#subscription_google_ai_ultra li", /copy the address your browser ends up on \(it starts with http:\/\/127\.0\.0\.1:51121\) and paste it here/
    assert_select "#subscription_google_ai_ultra label", "Address"

    pasted = "http://127.0.0.1:51121/oauth2callback?code=4%2F0Aabc&state=s"
    finish = stub_request(:post, "#{SIDECAR}/v1/subscriptions/google-ai-ultra/finish").with(body: { version: 4, id: "pending-3", code: pasted })
      .to_return(body: status(connected: true, version: 5).to_json)
    patch subscription_login_path("google-ai-ultra"), params: { login: { version: 4, id: "pending-3", code: pasted } }
    assert_requested finish
    assert_redirected_to subscriptions_path
    assert_match "Google AI Ultra plan", flash[:notice]
  end

  # Antigravity comes only through Google's own agy CLI, run as a tool:
  # no row, no sign-in and no disconnect here, and the sidecar is never asked.
  test "there is no Google Antigravity subscription: no row, and its sign-in and disconnect are not found" do
    stub_status("anthropic")
    stub_status("openai-codex")
    get subscriptions_path
    assert_response :success
    assert_select "#subscription_antigravity", count: 0
    assert_no_match(/antigravity/i, response.body)

    post subscription_login_path("antigravity"), params: { version: 0 }
    assert_response :not_found
    patch subscription_login_path("antigravity"), params: { login: { version: 0, id: "p", code: "c" } }
    assert_response :not_found
    delete subscription_path("antigravity"), params: { version: 0 }
    assert_response :not_found
    assert_not_requested :any, %r{/v1/subscriptions/antigravity}
  end

  test "a wrong or expired paste, a change in another tab, or an unconfirmed exchange says so and starts over" do
    stub_status("openai-codex")
    { "invalid_or_expired_oauth_completion" => [ 400, /doesn’t match/ ], "subscription_changed" => [ 412, /another tab/ ],
      "oauth_outcome_unconfirmed" => [ 503, /wasn’t confirmed/ ] }.each do |category, (code, message)|
      stub_request(:post, "#{SIDECAR}/v1/subscriptions/openai-codex/finish").to_return(status: code, body: { error: category }.to_json)
      patch subscription_login_path("openai-codex"), params: { login: { version: 4, id: "pending-1", code: "abc#s" } }
      assert_redirected_to subscriptions_path
      assert_match message, flash[:alert]
    end
  end

  test "disconnecting names the version it saw" do
    stub_status("openai-codex", connected: true, version: 5)
    gone = stub_request(:post, "#{SIDECAR}/v1/subscriptions/openai-codex/disconnect").with(body: { version: 5 }).to_return(body: status(version: 6).to_json)
    delete subscription_path("openai-codex"), params: { version: 5 }
    assert_requested gone
    assert_redirected_to subscriptions_path
    assert_match "can’t reach ChatGPT", flash[:notice]
  end

  test "only the two known subscriptions exist" do
    delete subscription_path("openai"), params: { version: 1 }
    assert_response :not_found
  end

  test "signed out, the console is not reachable" do
    delete sign_out_path
    get subscriptions_path
    assert_redirected_to sign_in_path
  end
end
