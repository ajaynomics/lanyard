require "test_helper"

# Without Cloudflare Access in front, every route faces the internet. Each one
# either needs a signed-in, admitted person or is listed here with what guards
# it instead (docs/open-routes.md says the same, for people).
class OpenRoutesTest < ActionDispatch::IntegrationTest
  OPEN = {
    "GET /sign_in" => "nothing to see but a button; rate limited",
    "POST /auth/ajent" => "OmniAuth's request phase: a CSRF token, then the provider; rate limited",
    "GET /auth/ajent/callback" => "the provider's signed answer, a verified email; rate limited",
    "GET /auth/failure" => "says sign-in did not complete; rate limited",
    "GET /native_sign_in/new" => "keeps the phone app's challenge and goes on to POST /auth/ajent; rate limited",
    "POST /native_sign_in" => "a one-time code with the verifier only the app holds; rate limited",
    "GET /screen_passes/:token" => "a one-time link's token, kept as a digest; shows a button and claims nothing; the first device only, for ten minutes; rate limited",
    "POST /screen_passes/:token" => "the button's claim: the same token, forgery protected; the first device only; rate limited",
    "DELETE /screen_passes/:token" => "the same token and the device that opened it; rate limited",
    "GET /sign_in_links/:token" => "a one-time link's token, kept as a digest, for 30 minutes; shows only a form; rate limited",
    "POST /sign_in_links/:sign_in_link_token/fill" => "the same token, used up by its first submit, which fills one empty entry; rate limited",
    "GET /mcp_client_secret_setup" => "blank one-use connector setup form; no token in the request; rate limited",
    "POST /mcp_client_secret_setup" => "a CSRF token and one-use setup token for one eligible connector; rate limited",
    "GET /google_account_start" => "blank canonical-origin form without a token; rate limited",
    "POST /google_account_start" => "same-origin form and one-use token; rate limited",
    "GET /connect/google/:token" => "her welcome email's signed link, three days and until her Gmail is connected; shows one button and issues nothing; rate limited",
    "POST /connect/google/:token" => "the button: the same signed link, forgery protected and same-origin, issues one Google start for her owner's own Gmail; rate limited",
    "POST /campfire/:token" => "the bot's secret token; rate limited per address and per token",
    "GET /sms/:token" => "the install's own SMS callback token, compared in constant time; only then is the text read, as the callback says it or read back from voip.ms by its id; rate limited per address",
    "GET /calendars/:token.ics" => "an agent's read-only calendar feed; its own token, reset by its owner; rate limited",
    "POST /telegram/:id" => "the bot's secret in Telegram's header, compared in constant time; rate limited per address and per bot",
    "POST /concourse/:id/push" => "the agent's push token, compared in constant time; rate limited per address and per agent",
    "POST /voice/webhooks" => "the configured project endpoint's signature, with a fresh timestamp; rate limited",
    "POST /agent/accesses" => "inside the host only, and RAILS_TOKEN",
    "POST /agent/invocations" => "inside the host only, and RAILS_TOKEN",
    "POST /agent/frames" => "inside the host only, and RAILS_TOKEN",
    "POST /agent/syncs" => "inside the host only, and RAILS_TOKEN",
    "POST /agent/sign_ins" => "inside the host only, and RAILS_TOKEN",
    "POST /agent/cards" => "inside the host only, and RAILS_TOKEN",
    "POST /agent/files" => "inside the host only, and RAILS_TOKEN",
    "POST /agent/uploads" => "inside the host only, and RAILS_TOKEN",
    "POST /agent/helpers" => "inside the host only, and RAILS_TOKEN",
    "POST /agent/held_posts" => "inside the host only, and RAILS_TOKEN",
    "POST /agent/sprite_images" => "inside the host only, and RAILS_TOKEN",
    "GET /up" => "says the app booted, nothing more",
    "GET /manifest" => "the app's name and icon",
    "GET /service-worker" => "a static script",
    "GET /configurations/:id" => "a Hotwire Native app's fixed path rules",
    "GET /connectors/callback" => "the existing single-use connector state, or the reserved Gmail state with its browser cookie, S256 and a matching account; rate limited",
    "GET /connectors/client" => "the install's Client ID Metadata Document: its name and callback, the same for everyone",
    "GET /icons/:id" => "the icon in the accent, from fixed names only",
    "GET /favicon.ico" => "the icon in the accent",
    "GET /apple-touch-icon.png" => "the icon in the accent",
    "GET /claude_subscription" => "a redirect to /subscriptions, which needs sign-in",
    "GET /recede_historical_location" => "Turbo Native's empty page",
    "GET /resume_historical_location" => "Turbo Native's empty page",
    "GET /refresh_historical_location" => "Turbo Native's empty page"
  }.freeze

  # Rails' own routes, refused by Rails: the mail ingresses answer 404 until one
  # is configured (mail arrives by IMAP), and the conductor only in development.
  REFUSED_BY_RAILS = %r{\A/rails/(action_mailbox|conductor)/}

  def routes
    Rails.application.routes.routes.filter_map do |route|
      path = route.path.spec.to_s.delete_suffix("(.:format)")
      next if route.verb.blank? || path == "/(*path)" # APP__REDIRECTS' hosts only (app_redirects_test.rb)
      [ "#{route.verb} #{path}", route.verb, path ]
    end.uniq
  end

  test "every route needs a signed-in person, or is listed with its guard" do
    open = []
    routes.each do |name, verb, path|
      next if path.match?(REFUSED_BY_RAILS) || OPEN.key?(name)
      process verb.downcase.to_sym, path.gsub(/[:*]\w+/, "1")
      # Not a 404: an unguarded route that finds no record 1 answers 404 too.
      # Routes whose own token turns a stranger away with 404 are listed in OPEN.
      refused = response.redirect? && response.location == sign_in_url || response.status.in?([ 401, 403 ])
      open << name unless refused
    end
    assert_empty open - OPEN.keys, "answers without a signed-in person, and is not listed in OpenRoutesTest::OPEN or docs/open-routes.md"
    assert_empty OPEN.keys - routes.map(&:first), "listed as open, but there is no such route"
  end

  test "carrier notices for retired text approvals have no route" do
    get "/sms_approval_notices", params: { id: 42 }

    assert_response :not_found
  end

  test "Rails' own mail and conductor routes refuse everyone here" do
    routes.select { |_, _, path| path.match?(REFUSED_BY_RAILS) }.each do |name, verb, path|
      process verb.downcase.to_sym, path.gsub(/[:*]\w+/, "1")
      assert_includes [ 403, 404 ], response.status, name
    end
  end

  test "docs/open-routes.md lists every open route" do
    doc = Rails.root.join("docs/open-routes.md").read
    OPEN.each_key { assert_includes doc, "`#{it}`" }
  end
end
