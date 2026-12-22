require "test_helper"
require_relative "../test_helpers/text_journey_helper"
require_relative "../test_helpers/fake_gmail"
require_relative "../test_helpers/fake_google_drive"
require_relative "../test_helpers/fake_google_calendar"

# The Google "done" bar end to end: starting from an older read-only sign-in,
# after one reconnect through the texted link, an owner by text archives mail
# (gmail.modify), edits a Drive file (drive) and moves a calendar event
# (calendar.events). The fake Google APIs grant the reconnected token only the
# scope the app actually asked Google for in its OAuth redirect.
class GoogleReconnectByTextJourneyTest < ActionDispatch::IntegrationTest
  include TextJourneyHelper

  NOON = Time.utc(2026, 12, 8, 20)
  EMAIL_SCOPE = "https://www.googleapis.com/auth/userinfo.email".freeze
  GMAIL_MODIFY = "https://www.googleapis.com/auth/gmail.modify".freeze
  DRIVE_FULL = "https://www.googleapis.com/auth/drive".freeze
  CALENDAR_EVENTS = "https://www.googleapis.com/auth/calendar.events".freeze
  WEEK = { "time_min" => "2026-12-08T12:00:00-08:00", "time_max" => "2026-12-15T12:00:00-08:00" }.freeze
  SNACKS = [ { "insertText" => { "endOfSegmentLocation" => {}, "text" => "Bring snacks." } } ].freeze

  setup do
    start_journey(self_serve: true)
    @agent.update!(time_zone: "Pacific Time (US & Canada)")
    @connectors = Rails.application.config.x.connectors
    Rails.application.config.x.connectors = @connectors.to_h.deep_merge(apps: { google: { client_id: "instance-id", client_secret: "instance-secret" } })
  end

  teardown do
    Rails.application.config.x.connectors = @connectors
    end_journey
  end

  test "after one reconnect by text, the owner archives newsletter mail with gmail.modify" do
    old_scope = "https://www.googleapis.com/auth/gmail.readonly https://www.googleapis.com/auth/gmail.compose"
    scopes = { "access-old-gmail" => old_scope }
    gmail = FakeGmail.new(scopes:)
    stub_request(:any, %r{\A#{FakeGmail::BASE}}).to_rack(gmail)
    stub_request(:get, "#{FakeGmail::BASE}/profile").to_return(body: { emailAddress: @owner.email }.to_json)
    gmail.deliver("t-picks", from: "Weekly Digest <digest@newsletter.example.test>", subject: "This week's picks")
    gmail.deliver("t-lunch", from: "Sam <sam@friends.example.test>", subject: "Lunch Friday?")

    connect_old(:gmail, token: "access-old-gmail", scope: old_scope)

    travel_to(NOON) do
      owner_texts("Archive my newsletter emails")
      ids = agent_calls("mcp__gmail__search_threads", { "query" => "from:newsletter" }, call_id: "g-search-1").result["threads"].pluck("thread_id")
      assert_equal %w[ t-picks ], ids

      refused = agent_calls("mcp__gmail__archive_threads", { "thread_ids" => ids }, call_id: "g-arch-1")
      assert_match(/\AReconnect Gmail.*link_to_connect/, refused.error)
      assert_empty gmail.changes

      requested_scopes = reconnect_by_text("gmail", old_scope:, scopes:, new_token: "access-reconnected-gmail")
      assert_includes requested_scopes, GMAIL_MODIFY, "OAuth reconnect asked Google for gmail.modify"

      owner_texts("Archive my newsletter emails")
      archived = agent_calls("mcp__gmail__archive_threads", { "thread_ids" => ids }, call_id: "g-arch-2")
      assert_nil archived.approval, "no card"
      assert_equal "succeeded", archived.state, archived.error
    end

    assert_includes scopes.fetch("access-reconnected-gmail").split, GMAIL_MODIFY
    assert_requested :post, "#{FakeGmail::BASE}/threads/t-picks/modify", headers: { "Authorization" => "Bearer access-reconnected-gmail" }
    assert_equal [ { thread: "t-picks", add: [], remove: [ "INBOX" ] } ], gmail.changes
    assert_equal %w[ UNREAD ], gmail.labels_of("t-picks")
    assert_equal %w[ INBOX UNREAD ], gmail.labels_of("t-lunch")
  end

  test "after one reconnect by text, the owner edits a Drive file with the full drive scope" do
    old_scope = "https://www.googleapis.com/auth/drive.readonly"
    scopes = { "access-old-drive" => old_scope }
    drive = FakeGoogleDrive.new(owner: @owner.email, scopes:)
    stub_request(:any, FakeGoogleDrive::HOSTS).to_rack(drive)
    drive.add("doc-party", name: "Party plan", text: "Saturday at 7.\n")
    drive.add("doc-budget", name: "Budget", text: "Rent.\n")

    connect_old(:drive, token: "access-old-drive", scope: old_scope)

    travel_to(NOON) do
      owner_texts("Add bring snacks to my party plan")
      refused = agent_calls("mcp__drive__edit_document", { "document_id" => "doc-party", "requests" => SNACKS }, call_id: "d-edit-1")
      assert_match(/\AReconnect Google Drive.*link_to_connect/, refused.error)
      assert_empty drive.changes

      requested_scopes = reconnect_by_text("drive", old_scope:, scopes:, new_token: "access-reconnected-drive")
      assert_includes requested_scopes, DRIVE_FULL, "OAuth reconnect asked Google for full drive scope"

      owner_texts("Add bring snacks to my party plan")
      found = agent_calls("mcp__drive__search_files", { "query" => "party plan" }, call_id: "d-find-2")
      assert_equal %w[ doc-party ], found.result["files"].pluck("file_id")

      edited = agent_calls("mcp__drive__edit_document", { "document_id" => "doc-party", "requests" => SNACKS }, call_id: "d-edit-2")
      assert_nil edited.approval, "no card"
      assert_equal "succeeded", edited.state, edited.error
    end

    assert_includes scopes.fetch("access-reconnected-drive").split, DRIVE_FULL
    assert_requested :post, "#{FakeGoogleDrive::DOCS}/documents/doc-party:batchUpdate", headers: { "Authorization" => "Bearer access-reconnected-drive" }
    assert_equal [ { edit: "doc-party", requests: %w[ insertText ] } ], drive.changes
    assert_equal "Saturday at 7.Bring snacks.\n", drive.text_of("doc-party")
    assert_equal "Rent.\n", drive.text_of("doc-budget")
  end

  test "after one reconnect by text, the owner moves a Calendar event with calendar.events" do
    old_scope = "https://www.googleapis.com/auth/calendar.calendarlist.readonly"
    scopes = { "access-old-cal" => old_scope }
    calendar = FakeGoogleCalendar.new(owner: @owner.email, scopes:)
    stub_request(:any, %r{\A#{FakeGoogleCalendar::BASE}}).to_rack(calendar)
    calendar.add("e-dentist", summary: "Dentist", start: "2026-12-10T10:00:00-08:00", finish: "2026-12-10T11:00:00-08:00")
    calendar.add("e-gym", summary: "Gym", start: "2026-12-10T18:00:00-08:00", finish: "2026-12-10T19:00:00-08:00")

    connect_old(:calendar, token: "access-old-cal", scope: old_scope)

    travel_to(NOON) do
      owner_texts("Move my dentist appointment to 3pm Thursday")
      refused = agent_calls("mcp__calendar__update_event",
        { "event_id" => "e-dentist", "start" => "2026-12-10T15:00:00-08:00", "end" => "2026-12-10T16:00:00-08:00" }, call_id: "c-move-1")
      assert_equal "failed", refused.state
      assert_empty calendar.changes

      requested_scopes = reconnect_by_text("calendar", old_scope:, scopes:, new_token: "access-reconnected-cal")
      assert_includes requested_scopes, CALENDAR_EVENTS, "OAuth reconnect asked Google for calendar.events"

      owner_texts("Move my dentist appointment to 3pm Thursday")
      found = agent_calls("mcp__calendar__list_events", WEEK.merge("query" => "dentist"), call_id: "c-list-2")
      assert_equal %w[ e-dentist ], found.result["events"].pluck("event_id")

      moved = agent_calls("mcp__calendar__update_event",
        { "event_id" => "e-dentist", "start" => "2026-12-10T15:00:00-08:00", "end" => "2026-12-10T16:00:00-08:00" }, call_id: "c-move-2")
      assert_nil moved.approval, "no card"
      assert_equal "succeeded", moved.state, moved.error
    end

    assert_includes scopes.fetch("access-reconnected-cal").split, CALENDAR_EVENTS
    assert_requested :patch, "#{FakeGoogleCalendar::BASE}/calendars/primary/events/e-dentist",
      query: { "sendUpdates" => "none" }, headers: { "Authorization" => "Bearer access-reconnected-cal" }
    assert_equal [ { patch: "e-dentist", fields: %w[ end start ], send_updates: "none" } ], calendar.changes
    assert_equal [ "2026-12-10T15:00:00-08:00", "2026-12-10T16:00:00-08:00" ],
      calendar.events["e-dentist"].values_at("start", "end").map { it["dateTime"] }
    assert_equal "2026-12-10T18:00:00-08:00", calendar.events["e-gym"].dig("start", "dateTime")
  end

  private
    def connect_old(service, token:, scope:)
      @conversation.mcp_servers.create!(**McpServer.gallery_attributes(service), user: @owner, name: service.to_s, enabled: true,
        oauth_scope: scope, refreshed_at: Time.current,
        oauth_tokens: { "access_token" => token, "refresh_token" => "refresh-old", "expires_at" => 1.hour.from_now.to_i,
          "scope" => "#{scope} openid #{EMAIL_SCOPE}" })
    end

    # The agent texts a reconnect link; opening it with no session hands to Google
    # with only the missing scopes, and the honest token fake grants the new token
    # strictly the union of old_scope and what the OAuth redirect actually asked for.
    def reconnect_by_text(service, old_scope:, scopes:, new_token:)
      linked = agent_calls("link_to_connect", { "service" => service }, call_id: "link-#{service}")
      assert_equal "succeeded", linked.state, linked.error
      link = texts_to_owner.last.to_s[%r{\Ahttps?://\S+\z}]
      assert link, "app texted the reconnect link: #{texts_to_owner.last.inspect}"

      host! URI(link).host
      get URI(link).path
      assert_response :success
      post URI(link).path, headers: { "Sec-Fetch-Site" => "same-origin" }
      assert_response :see_other

      google = URI(response.location)
      assert_equal "accounts.google.com", google.host
      asked = URI.decode_www_form(google.query).to_h
      assert_equal "true", asked["include_granted_scopes"]
      requested = asked.fetch("scope").split
      granted = (old_scope.split + requested + [ "openid", EMAIL_SCOPE ]).uniq.join(" ")
      scopes[new_token] = granted

      stub_request(:post, "https://oauth2.googleapis.com/token").to_return(body: { access_token: new_token,
        refresh_token: "refresh-new", expires_in: 3600, token_type: "Bearer", scope: granted }.to_json)
      stub_request(:get, "https://openidconnect.googleapis.com/v1/userinfo").to_return(body: { email: @owner.email,
        email_verified: true, sub: "google-owner-sub" }.to_json)

      get URI(asked.fetch("redirect_uri")).path, params: { state: asked.fetch("state"), code: "synthetic-code", iss: "https://accounts.google.com" }
      assert_response :success
      assert_select "h1", text: /connected/i
      settle_jobs
      requested
    end
end
