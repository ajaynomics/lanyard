require "test_helper"
require_relative "../test_helpers/text_journey_helper"

# Journey 3, connect by text: she texts "connect my calendar"; her agent asks
# the app to send her a link (Tool::LinkToConnect), which texts it to her cell
# itself; opened on her phone, where she has no
# session with the app, it ends "Connected", and her next text's run has the
# calendar's tools.
class ConnectByTextJourneyTest < ActionDispatch::IntegrationTest
  include TextJourneyHelper

  # The install's own Google app, made up, so the calendar is one to connect.
  setup do
    start_journey
    @connectors = Rails.application.config.x.connectors
    Rails.application.config.x.connectors = @connectors.to_h.deep_merge(apps: { google: { client_id: "instance-id", client_secret: "instance-secret" } })
  end
  teardown do
    Rails.application.config.x.connectors = @connectors
    end_journey
  end

  test "connect my calendar gets a link by text that, opened with no session, ends Connected, and the next text uses the calendar" do
    owner_texts("Connect my calendar")
    agent_calls("link_to_connect", { "service" => "calendar" })
    link = texts_to_owner.last.to_s[%r{\Ahttps?://\S+\z}]
    assert link, "the app texted her the link itself: #{texts_to_owner.last.inspect}"

    # Opened on her phone, where she has no session with the app, on the address it names.
    host! URI(link).host
    get URI(link).path
    follow_redirect! while response.redirect? && URI(response.location).host.in?([ nil, URI(link).host ])
    assert_response :success, "opened with no session"
    button = css_select("form[method=post]").find { it["action"] == URI(link).path }
    assert button, "one button to connect it: #{css_select("h1").map(&:text)}"

    # Her button hands her to Google; Google, faked here, sends her back with a code for her own account.
    post URI(link).path, params: { authenticity_token: button.at_css("input[name=authenticity_token]")&.[]("value") }.compact,
      headers: { "Sec-Fetch-Site" => "same-origin" }
    google = URI(response.location)
    assert_equal "accounts.google.com", google.host, "handed to Google"
    asked = URI.decode_www_form(google.query).to_h
    stub_request(:post, "https://oauth2.googleapis.com/token").to_return(body: { access_token: "synthetic-access", refresh_token: "synthetic-refresh",
      expires_in: 3600, token_type: "Bearer", scope: "#{asked["scope"]} https://www.googleapis.com/auth/userinfo.email" }.to_json)
    stub_request(:get, "https://openidconnect.googleapis.com/v1/userinfo").to_return(body: { email: @owner.email, email_verified: true, sub: "google-owner-sub" }.to_json)
    get URI(asked["redirect_uri"]).path, params: { state: asked["state"], code: "synthetic-code", iss: "https://accounts.google.com" }
    assert_response :success
    assert_select "h1", text: /connected/i

    # Refresh lists the connector's tools and notifies the agent's thread so it confirms by text.
    assert_enqueued_with(job: McpServerRefreshJob)
    2.times { perform_enqueued_jobs(except: Push::DeliveryJob) }
    assert @agent.conversation.submissions.where("request_id LIKE ?", "connected:%").exists?, "McpServerRefreshJob notified the agent's thread"
    assert_includes thread_words.last, "Google Calendar is connected."
    assert_includes thread_words.last, "Tell the person, where you sent the link."

    confirmation = agent_calls("send_text", { "to" => CELL, "body" => "Google Calendar is connected." })
    assert_equal "succeeded", confirmation.state, "confirming to the owner's phone sends without waiting for approval"
    assert_equal "Google Calendar is connected.", texts_to_owner.last

    owner_texts("What's on my calendar today?")
    tools = @submissions.last.dig("definition", "tools").to_a.map { it["name"] }
    assert tools.any? { it.start_with?("mcp__calendar__") }, "the next run has the connected calendar's own tools: #{tools.grep(/calendar/)}"
  end
end
