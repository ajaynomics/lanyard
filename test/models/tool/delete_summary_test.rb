require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/caldav_test_helper"

class Tool::DeleteSummaryTest < ActiveSupport::TestCase
  include AgentTestHelper
  include CaldavTestHelper
  include ActiveJob::TestHelper

  GMAIL = "https://gmail.googleapis.com/gmail/v1/users/me".freeze
  CALENDAR = "https://www.googleapis.com/calendar/v3".freeze
  DRIVE = "https://www.googleapis.com/drive/v3".freeze

  setup do
    install_sidecar_settings
    @items = install_caldav
    @user = create_user(name: "Maya")
    @agent = @user.agents.sole
    @agent.update!(time_zone: "Eastern Time (US & Canada)", caldav_username: "agent-1", caldav_password: "app-password")
    @conversation = create_conversation(@agent)
  end

  teardown do
    remove_caldav
    remove_sidecar_settings
  end

  test "calendar delete preview formats all-day, multi-day, repeat rules, first non-blank note line, and unavailable states" do
    caldav_put "calendar", "evt-allday", <<~ICS.gsub("\n", "\r\n")
      BEGIN:VCALENDAR
      VERSION:2.0
      PRODID:-//Test//EN
      BEGIN:VEVENT
      UID:evt-allday
      SUMMARY:Conference
      DTSTART;VALUE=DATE:20261220
      DTEND;VALUE=DATE:20261223
      RRULE:FREQ=YEARLY;INTERVAL=2;COUNT=3
      DESCRIPTION:\\n  First detail line  \\nSecond line
      END:VEVENT
      END:VCALENDAR
    ICS

    evt_invocation = receive("calendar_delete", { "list" => "calendar", "id" => "evt-allday" }, "cal-allday")
    assert evt_invocation.approvable?
    assert_equal "Delete “Conference”?", evt_invocation.approval_title
    assert_equal "Conference", evt_invocation.details.fetch("Title")
    assert_equal "Sun 20 Dec 2026 to Tue 22 Dec 2026, all day", evt_invocation.details.fetch("When")
    assert_equal "Maya's calendar", evt_invocation.details.fetch("Calendar")
    assert_equal "Every 2 years (3 times)", evt_invocation.details.fetch("Repeats")
    assert_equal "First detail line", evt_invocation.details.fetch("Notes")

    # Missing list display name never falls back to raw list id.
    caldav_put "tasks-raw-123", "t1", <<~ICS.gsub("\n", "\r\n")
      BEGIN:VCALENDAR
      VERSION:2.0
      PRODID:-//Test//EN
      BEGIN:VTODO
      UID:t1
      SUMMARY:Call plumber
      RRULE:FREQ=DAILY
      END:VTODO
      END:VCALENDAR
    ICS
    no_list_name = receive("calendar_delete", { "list" => "tasks-raw-123", "id" => "t1" }, "cal-nolist")
    assert_nil no_list_name.details["List"]
    assert_equal "Every day", no_list_name.details.fetch("Repeats")
    assert_not_includes no_list_name.details.values.join(" "), "tasks-raw-123"

    missing = receive("calendar_delete", { "list" => "tasks", "id" => "missing-999" }, "cal-missing")
    assert missing.approvable?, "failed lookup still keeps Allow once enabled"
    assert_equal "Delete this calendar item?", missing.approval_title
    assert_equal "Couldn’t read this calendar item, so its details aren’t shown.", missing.preview.fetch("unavailable")
    assert_empty missing.details
    assert_includes Invocation::Card.new(missing).as_json.fetch(:note), "Couldn’t read this calendar item, so its details aren’t shown."
  end

  test "delete_document preview shows title, type, and first line of notes, or couldn’t-read without bare id" do
    doc = @agent.documents.create!(title: "Packing list", kind: "markdown")
    doc.revise("\n- Passport\n- Charger\n", by: "agent")

    invocation = receive("delete_document", { "document_id" => doc.id }, "doc-1")
    assert_equal "Delete “Packing list”?", invocation.approval_title
    assert_equal({ "Title" => "Packing list", "Type" => "Markdown", "Notes" => "- Passport" }, invocation.details)

    missing = receive("delete_document", { "document_id" => 987_654 }, "doc-missing")
    assert missing.approvable?
    assert_equal "Delete this document?", missing.approval_title
    assert_equal "Couldn’t read this document, so its details aren’t shown.", missing.preview.fetch("unavailable")
    assert_empty missing.details
    assert_equal "Couldn’t read this document, so its details aren’t shown.", Invocation::Card.new(missing).as_json.fetch(:note)
    assert_not_includes shown(missing), "987654"
  end

  test "remove_routine preview shows schedule and What it does, or couldn’t-read without bare id" do
    routine = @agent.routines.create!(schedule: "every weekday at 8am", prompt: "Check the inbox.\nOnly reply if urgent.")

    invocation = receive("remove_routine", { "id" => routine.id }, "rtn-1")
    assert_equal "Stop this reminder?", invocation.approval_title
    assert_equal({ "Schedule" => "every weekday at 8am", "What it does" => "Check the inbox." }, invocation.details)

    missing = receive("remove_routine", { "id" => 555_444 }, "rtn-missing")
    assert missing.approvable?
    assert_equal "Couldn’t read this reminder, so its details aren’t shown.", missing.preview.fetch("unavailable")
    assert_empty missing.details
    assert_not_includes shown(missing), "555444"
  end

  test "forget_note preview shows Name and Note, or couldn’t-read without leaking key" do
    @agent.memory_lines.remember("door_code", "4815\nFront porch")

    invocation = receive("forget_note", { "key" => "door_code" }, "note-1")
    assert_equal({ "Name" => "door_code", "Note" => "4815" }, invocation.details)

    missing = receive("forget_note", { "key" => "secret_key_99" }, "note-missing")
    assert missing.approvable?
    assert_equal "Couldn’t read this note, so its details aren’t shown.", missing.preview.fetch("unavailable")
    assert_empty missing.details
    assert_not_includes shown(missing), "secret_key_99"
  end

  test "campfire_delete_room preview shows room name, or couldn’t-read without bare room number" do
    @agent.update!(tool_names: @agent.tool_names + %w[ campfire_delete_room ])
    @agent.create_campfire_bot!(bot_key: "1-abc", confirmed_at: Time.current, rooms: { "42" => "Launch" })
    stub_request(:get, "https://chat.example.com/session/new").to_return(status: 500)

    with_setting(:app, :campfire, true) do
      with_setting(:campfire, :url, "https://chat.example.com") do
        with_setting(:campfire, :admin_email, "admin@example.com") do
          with_setting(:campfire, :admin_password, "correct-horse") do
            invocation = receive("campfire_delete_room", { "room" => 42 }, "room-1")
            assert_equal "Delete “Launch”?", invocation.approval_title
            assert_equal({ "Room" => "Launch" }, invocation.details)

            missing = receive("campfire_delete_room", { "room" => 999 }, "room-missing")
            assert missing.approvable?
            assert_equal "Delete this Campfire room?", missing.approval_title
            assert_equal "Couldn’t read this Campfire room, so its details aren’t shown.", missing.preview.fetch("unavailable")
            assert_not_includes shown(missing), "999"
          end
        end
      end
    end
  end

  test "Google delete previews (delete_draft, trash_threads, delete_event) hide bare ids on found and failure" do
    gmail = @user.mcp_servers.create!(name: "gmail", url: "https://gmailmcp.googleapis.com/mcp", oauth_tokens: { "access_token" => "tok", "expires_at" => 1.hour.from_now.to_i }, tools: McpServer::Google.listing(:gmail))
    cal = @user.mcp_servers.create!(name: "calendar", url: "https://calendarmcp.googleapis.com/mcp", oauth_tokens: { "access_token" => "tok", "expires_at" => 1.hour.from_now.to_i }, tools: McpServer::Google.listing(:calendar))
    make_core(@agent, gmail, cal)

    raw_mail = Base64.urlsafe_encode64("From: me@example.com\r\nTo: sam@example.com\r\nSubject: Lease renewal\r\n\r\nPlease review attached.\r\nSigned")
    stub_request(:get, "#{GMAIL}/drafts/draft-xyz-1?format=raw").to_return(json_response(message: { raw: raw_mail }))
    draft_call = receive("mcp__gmail__delete_draft", { "draft_id" => "draft-xyz-1" }, "gd-1")
    assert_equal "Delete “Lease renewal”?", draft_call.approval_title
    assert_equal({ "Subject" => "Lease renewal", "To" => "sam@example.com", "Notes" => "Please review attached." }, draft_call.details)
    assert_not_includes shown(draft_call), "draft-xyz-1"

    stub_request(:get, "#{GMAIL}/threads/thr-1?format=full").to_return(json_response(id: "thr-1", messages: [ { id: "m1", threadId: "thr-1", payload: { headers: [ { name: "Subject", value: "Invoices" }, { name: "From", value: "Pat <pat@example.com>" } ], mimeType: "text/plain", body: { data: Base64.urlsafe_encode64("Hello") } } } ]))
    single_trash = receive("mcp__gmail__trash_threads", { "thread_ids" => [ "thr-1" ] }, "gt-1")
    assert_equal "Move “Invoices” to the bin?", single_trash.approval_title
    assert_equal({ "Subject" => "Invoices", "From" => "Pat <pat@example.com>" }, single_trash.details)
    assert_not_includes shown(single_trash), "thr-1"

    multi_trash = receive("mcp__gmail__trash_threads", { "thread_ids" => %w[ thr-1 thr-1 ] }, "gt-multi")
    assert_equal "Move these emails to the bin?", multi_trash.approval_title
    assert_equal({ "Emails" => "Invoices · Pat <pat@example.com>\nInvoices · Pat <pat@example.com>" }, multi_trash.details)
    assert_not_includes shown(multi_trash), "thr-1"

    stub_request(:get, "#{GMAIL}/threads/thr-2?format=full").to_return(status: 404, body: { error: { message: "Not found" } }.to_json)
    failed_trash = receive("mcp__gmail__trash_threads", { "thread_ids" => [ "thr-2" ] }, "gt-fail")
    assert failed_trash.approvable?
    assert_equal "Move this email to the bin?", failed_trash.approval_title
    assert_equal "Couldn’t read this email, so its details aren’t shown.", failed_trash.preview.fetch("unavailable")
    assert_not_includes shown(failed_trash), "thr-2"

    stub_request(:get, "#{CALENDAR}/users/me/calendarList").to_return(json_response(items: [ { id: "cal-secret-id", summary: "Family", primary: false } ]))
    stub_request(:get, "#{CALENDAR}/calendars/cal-secret-id/events/evt-secret-9").to_return(json_response(
      id: "evt-secret-9", summary: "Board meeting", start: { dateTime: "2026-12-16T10:00:00-05:00" },
      end: { dateTime: "2026-12-16T11:30:00-05:00" }, recurrence: [ "RRULE:FREQ=MONTHLY;BYMONTHDAY=16" ],
      description: "Agenda in folder\nSecond line"))
    evt_call = receive("mcp__calendar__delete_event", { "calendar_id" => "cal-secret-id", "event_id" => "evt-secret-9" }, "ge-1")
    assert_equal "Delete “Board meeting”?", evt_call.approval_title
    assert_equal "Board meeting", evt_call.details.fetch("Title")
    assert_equal "Family", evt_call.details.fetch("Calendar")
    assert_equal "Every month on day 16", evt_call.details.fetch("Repeats")
    assert_equal "Agenda in folder", evt_call.details.fetch("Notes")
    assert_not_includes shown(evt_call), "cal-secret-id"
    assert_not_includes shown(evt_call), "evt-secret-9"
  end

  test "Google delete_event preview words each kind of time and repeat rule in the agent's zone" do
    cal = @user.mcp_servers.create!(name: "calendar", url: "https://calendarmcp.googleapis.com/mcp", oauth_tokens: { "access_token" => "tok", "expires_at" => 1.hour.from_now.to_i }, tools: McpServer::Google.listing(:calendar))
    make_core(@agent, cal)
    stub_request(:get, "#{CALENDAR}/users/me/calendarList").to_return(json_response(items: [ { id: "primary", summary: "Mine", primary: true } ]))

    {
      "same-day" => [ { dateTime: "2026-12-16T15:00:00Z" }, { dateTime: "2026-12-16T16:30:00Z" }, "RRULE:FREQ=WEEKLY;INTERVAL=1;BYDAY=MO,WE",
        "Wed 16 Dec 2026, 10:00 AM to 11:30 AM", "Every week on Monday and Wednesday" ],
      "overnight" => [ { dateTime: "2026-12-16T22:00:00-05:00" }, { dateTime: "2026-12-17T01:00:00-05:00" }, "RRULE:FREQ=MONTHLY;BYDAY=-1FR,2TU,3XX",
        "Wed 16 Dec 2026, 10:00 PM to Thu 17 Dec 2026, 1:00 AM", "Every month on the last Friday and the 2nd Tuesday" ],
      "instant" => [ { dateTime: "2026-12-16T10:00:00-05:00" }, { dateTime: "2026-12-16T10:00:00-05:00" }, "RRULE:FREQ=DAILY;UNTIL=20270131T000000Z",
        "Wed 16 Dec 2026, 10:00 AM", "Every day until 31 Jan 2027" ],
      "one-day" => [ { date: "2026-12-20" }, { date: "2026-12-21" }, "RRULE:FREQ=HOURLY;COUNT=5",
        "Sun 20 Dec 2026, all day", "FREQ=HOURLY;COUNT=5" ],
      "unreadable" => [ { dateTime: "not a time" }, {}, "RRULE:FREQ=DAILY;UNTIL=20271399",
        nil, "Every day" ]
    }.each do |id, (start, finish, rule, words, repeats)|
      stub_request(:get, "#{CALENDAR}/calendars/primary/events/#{id}").to_return(json_response(id: id, start: start, end: finish, recurrence: [ rule ]))
      details = receive("mcp__calendar__delete_event", { "event_id" => id }, "ge-#{id}").details
      assert_equal [ words, repeats ], details.values_at("When", "Repeats"), id
    end

    assert_equal "Delete this event?", @conversation.invocations.find_by!(call_id: "ge-instant").approval_title
  end

  test "calendar delete preview gives a task's due day or time" do
    { "due-day" => [ "DUE;VALUE=DATE:20261224", "Thu 24 Dec 2026, all day" ], "due-time" => [ "DUE:20261224T150000Z", "Thu 24 Dec 2026 at 10:00 AM" ] }.each do |id, (due, words)|
      caldav_put "tasks", id, <<~ICS.gsub("\n", "\r\n")
        BEGIN:VCALENDAR
        VERSION:2.0
        PRODID:-//Test//EN
        BEGIN:VTODO
        UID:#{id}
        SUMMARY:Wrap gifts
        #{due}
        END:VTODO
        END:VCALENDAR
      ICS
      assert_equal words, receive("calendar_delete", { "list" => "tasks", "id" => id }, "cal-#{id}").details.fetch("Due"), id
    end
  end

  test "a Google event delete card says whether its guests are told, and a failed lookup says so and is reported" do
    cal = @user.mcp_servers.create!(name: "calendar", url: "https://calendarmcp.googleapis.com/mcp", oauth_tokens: { "access_token" => "tok", "expires_at" => 1.hour.from_now.to_i }, tools: McpServer::Google.listing(:calendar))
    make_core(@agent, cal)
    stub_request(:get, "#{CALENDAR}/users/me/calendarList").to_return(json_response(items: [ { id: "primary", summary: "Maya", primary: true } ]))
    stub_request(:get, "#{CALENDAR}/calendars/primary/events/evt-guests-1").to_return(json_response(
      id: "evt-guests-1", summary: "Team lunch", start: { dateTime: "2026-12-16T12:00:00-05:00" }, end: { dateTime: "2026-12-16T13:00:00-05:00" },
      organizer: { email: "maya@example.test", self: true },
      attendees: [ { email: "maya@example.test", self: true }, { email: "sam@example.test" }, { email: "pat@example.test" } ]))

    quiet = receive("mcp__calendar__delete_event", { "event_id" => "evt-guests-1", "send_updates" => "none" }, "ge-quiet")
    assert_equal "sam@example.test and pat@example.test", quiet.details.fetch("Guests")
    assert_equal "None sent", quiet.details.fetch("Cancellation email")
    assert_not_includes Invocation::Card.new(quiet).as_json.to_json, "evt-guests-1"

    stub_request(:get, "#{CALENDAR}/calendars/primary/events/evt-many-4").to_return(json_response(
      id: "evt-many-4", summary: "Offsite", start: { date: "2026-12-21" }, end: { date: "2026-12-22" }, organizer: { email: "maya@example.test", self: true },
      attendees: [ { email: "maya@example.test", self: true }, { email: "sam@example.test" }, { email: "pat@example.test" }, { email: "lee@example.test" } ]))
    told = receive("mcp__calendar__delete_event", { "event_id" => "evt-many-4", "send_updates" => "all" }, "ge-told")
    assert_equal "sam@example.test and 2 others", told.details.fetch("Guests")
    assert_equal "Goes to every guest", told.details.fetch("Cancellation email")
    outside = receive("mcp__calendar__delete_event", { "event_id" => "evt-many-4", "send_updates" => "externalOnly" }, "ge-outside")
    assert_equal "Goes only to guests who don’t use Google Calendar", outside.details.fetch("Cancellation email")

    stub_request(:get, "#{CALENDAR}/calendars/primary/events/evt-theirs-3").to_return(json_response(
      id: "evt-theirs-3", summary: "Their party", start: { date: "2026-12-19" }, end: { date: "2026-12-20" },
      organizer: { email: "sam@example.test" }, attendees: [ { email: "maya@example.test", self: true }, { email: "sam@example.test", organizer: true } ]))
    theirs = receive("mcp__calendar__delete_event", { "event_id" => "evt-theirs-3", "send_updates" => "all" }, "ge-theirs")
    assert_equal "None sent", theirs.details.fetch("Cancellation email"), "only the organiser's delete tells the guests"

    # An event already gone is Google answering as it should, as a CalDAV item gone is (#1505): its card falls
    # back and nothing is reported. Any other Google fault on the card still is.
    stub_request(:get, "#{CALENDAR}/calendars/primary/events/evt-gone-2").to_return(status: 404, body: { error: { message: "Not found" } }.to_json)
    missing = nil
    assert_no_error_reported do
      missing = receive("mcp__calendar__delete_event", { "event_id" => "evt-gone-2" }, "ge-missing")
    end
    assert missing.approvable?
    assert_equal "Delete this event?", missing.approval_title
    assert_equal({ "Title" => "#{@agent.name} couldn’t read this event." }, missing.details)
    assert_not_includes Invocation::Card.new(missing).as_json.to_json, "evt-gone-2"

    # Google answers 410 Gone for an event deleted since: the same slip, the same class.
    stub_request(:get, "#{CALENDAR}/calendars/primary/events/evt-gone-410").to_return(status: 410, body: { error: { message: "Resource has been deleted" } }.to_json)
    assert_raises(DurableAssistants::Google::NotFound) { DurableAssistants::Google.request("tok", :get, "#{CALENDAR}/calendars/primary/events/evt-gone-410") }
    deleted = nil
    assert_no_error_reported do
      deleted = receive("mcp__calendar__delete_event", { "event_id" => "evt-gone-410" }, "ge-deleted")
    end
    assert_equal({ "Title" => "#{@agent.name} couldn’t read this event." }, deleted.details)

    stub_request(:get, "#{CALENDAR}/calendars/primary/events/evt-down-5").to_return(status: 503, body: { error: { message: "Backend Error" } }.to_json)
    down = nil
    assert_error_reported(DurableAssistants::Google::Error) do
      down = receive("mcp__calendar__delete_event", { "event_id" => "evt-down-5" }, "ge-down")
    end
    assert_equal({ "Title" => "#{@agent.name} couldn’t read this event." }, down.details)
  end

  test "a Google event with no other guests shows neither Guests nor Cancellation email" do
    cal = @user.mcp_servers.create!(name: "calendar", url: "https://calendarmcp.googleapis.com/mcp", oauth_tokens: { "access_token" => "tok", "expires_at" => 1.hour.from_now.to_i }, tools: McpServer::Google.listing(:calendar))
    make_core(@agent, cal)
    stub_request(:get, "#{CALENDAR}/users/me/calendarList").to_return(json_response(items: [ { id: "primary", summary: "Maya", primary: true } ]))
    { "evt-alone-5" => [ { email: "maya@example.test", self: true } ], "evt-bare-6" => nil }.each do |id, attendees|
      stub_request(:get, "#{CALENDAR}/calendars/primary/events/#{id}").to_return(json_response(
        { id: id, summary: "Focus time", start: { date: "2026-12-17" }, end: { date: "2026-12-18" }, organizer: { email: "maya@example.test", self: true }, attendees: attendees }.compact))
      card = receive("mcp__calendar__delete_event", { "event_id" => id, "send_updates" => "all" }, "ge-#{id}")
      assert_equal "Focus time", card.details.fetch("Title"), id
      assert_equal [], card.details.keys & [ "Guests", "Cancellation email" ], id
    end
  end

  test "a Google event delete card whose sign-in Google turns away reports it and keeps its fallback" do
    cal = @user.mcp_servers.create!(name: "calendar", url: "https://calendarmcp.googleapis.com/mcp", oauth_tokens: { "access_token" => "tok", "refresh_token" => "refresh-tok", "expires_at" => 1.hour.from_now.to_i }, tools: McpServer::Google.listing(:calendar))
    make_core(@agent, cal)
    stub_request(:get, %r{\A#{CALENDAR}/}).to_return(status: 401)
    refresh = stub_request(:post, "https://oauth2.googleapis.com/token").with(body: hash_including("refresh_token" => "refresh-tok")).to_return(status: 400, body: { error: "invalid_grant" }.to_json)
    refused = nil
    assert_error_reported(DurableAssistants::Google::Error) do
      refused = receive("mcp__calendar__delete_event", { "event_id" => "evt-401-7" }, "ge-unauthorized")
    end
    assert_requested refresh, times: 1
    assert cal.reload.sign_in_needed?
    assert_nil cal.oauth_tokens
    assert refused.approvable?
    assert_equal({ "title" => "Delete this event?", "fields" => { "Title" => "#{@agent.name} couldn’t read this event." } }, refused.preview)
    assert_not_includes Invocation::Card.new(refused).as_json.to_json, "evt-401-7"
  end

  # A missing item is the server answering as it should (Caldav::NotFound, GlitchTip 2572): not reported. A server
  # fault on the card still is (calendar_invites_test.rb).
  test "a CalDAV delete card for an item that is gone reports nothing, keeping its fallback" do
    missing = nil
    assert_no_error_reported do
      missing = receive("calendar_delete", { "list" => "calendar", "id" => "missing-998" }, "cal-missing-reported")
    end
    assert missing.approvable?
    assert_equal "Delete this calendar item?", missing.approval_title
  end

  # A move shows the file to everyone who can see the folder, so its card names both and says who that is.
  test "a Drive move card names the file and the folder and says who can see that folder, without bare ids" do
    drive_connector
    drive_name("file-secret-1", "Tax return 2026.pdf")
    drive_name("fold-team-2", "Team")
    drive_permissions("fold-team-2", { type: "user", role: "owner", emailAddress: "maya@example.test" },
      { type: "user", role: "writer", emailAddress: "sam@example.test" }, { type: "user", role: "reader", emailAddress: "pat@example.test" },
      { type: "domain", role: "reader", domain: "example.test" })
    shared = receive("mcp__drive__move_file", { "file_id" => "file-secret-1", "folder_id" => "fold-team-2" }, "dm-shared")
    assert shared.approvable?
    assert_equal "Move “Tax return 2026.pdf” into “Team”?", shared.approval_title
    assert_equal({ "File" => "Tax return 2026.pdf", "Folder" => "Team",
      "Who can see that folder" => "sam@example.test, pat@example.test and everyone at example.test" }, shared.details)
    assert_not_includes shown(shared), "file-secret-1"
    assert_not_includes shown(shared), "fold-team-2"

    drive_name("fold-many-3", "Board")
    drive_permissions("fold-many-3", { type: "user", role: "owner", emailAddress: "maya@example.test" },
      *%w[ a b c d ].map { { type: "group", role: "reader", emailAddress: "#{it}@example.test" } }, { type: "user", role: "reader" }, next_page: "p2")
    assert_equal "a@example.test, b@example.test and 3 others, and more not listed here",
      receive("mcp__drive__move_file", { "file_id" => "file-secret-1", "folder_id" => "fold-many-3" }, "dm-many").details.fetch("Who can see that folder")

    drive_name("fold-link-4", "Public")
    drive_permissions("fold-link-4", { type: "user", role: "owner", emailAddress: "maya@example.test" }, { type: "anyone", role: "reader" },
      { type: "user", role: "reader", emailAddress: "sam@example.test" })
    assert_equal "Anyone with the link",
      receive("mcp__drive__move_file", { "file_id" => "file-secret-1", "folder_id" => "fold-link-4" }, "dm-link").details.fetch("Who can see that folder")

    drive_name("fold-mine-5", "Private")
    drive_permissions("fold-mine-5", { type: "user", role: "owner", emailAddress: "Maya@Example.test" })
    assert_equal({ "File" => "Tax return 2026.pdf", "Folder" => "Private", "Who can see that folder" => "Only you" },
      receive("mcp__drive__move_file", { "file_id" => "file-secret-1", "folder_id" => "fold-mine-5" }, "dm-mine").details)

    # Someone else's folder, shared with her: its owner gains the file, so the card names them.
    drive_name("fold-bob-7", "Bob's team")
    drive_permissions("fold-bob-7", { type: "user", role: "owner", emailAddress: "bob@example.test" },
      { type: "user", role: "writer", emailAddress: "maya@example.test" })
    assert_equal "bob@example.test",
      receive("mcp__drive__move_file", { "file_id" => "file-secret-1", "folder_id" => "fold-bob-7" }, "dm-bob").details.fetch("Who can see that folder")

    # An account Drive won't name (no address) still counts, never silently dropped.
    drive_name("fold-hidden-8", "Hidden")
    drive_permissions("fold-hidden-8", { type: "user", role: "owner", emailAddress: "maya@example.test" }, { type: "user", role: "reader" },
      { type: "group", role: "reader" })
    assert_equal "2 accounts Drive doesn’t name",
      receive("mcp__drive__move_file", { "file_id" => "file-secret-1", "folder_id" => "fold-hidden-8" }, "dm-hidden").details.fetch("Who can see that folder")
    drive_name("fold-mixed-9", "Mixed")
    drive_permissions("fold-mixed-9", { type: "user", role: "owner", emailAddress: "bob@example.test" }, { type: "user", role: "reader" })
    assert_equal "bob@example.test and 1 account Drive doesn’t name",
      receive("mcp__drive__move_file", { "file_id" => "file-secret-1", "folder_id" => "fold-mixed-9" }, "dm-mixed").details.fetch("Who can see that folder")

    root = receive("mcp__drive__move_file", { "file_id" => "file-secret-1", "folder_id" => "root" }, "dm-root")
    assert_equal "Move “Tax return 2026.pdf” into “My Drive”?", root.approval_title
    assert_equal({ "File" => "Tax return 2026.pdf", "Folder" => "My Drive", "Who can see that folder" => "Only you" }, root.details)
    assert_not_requested :get, %r{\A#{DRIVE}/files/root}
    assert_requested :get, "#{DRIVE}/about", query: { fields: "user(emailAddress)" }, times: 7
  end

  # Google can answer /about with no address: nothing is then hers to leave out, so a nameless account still counts.
  test "a Drive move card whose own address is unknown still counts accounts Drive doesn't name" do
    drive_connector
    stub_request(:get, "#{DRIVE}/about").with(query: { fields: "user(emailAddress)" }).to_return(json_response(user: {}))
    drive_name("file-secret-1", "Tax return 2026.pdf")
    drive_name("fold-bob-7", "Bob's team")
    drive_permissions("fold-bob-7", { type: "user", role: "owner", emailAddress: "bob@example.test" }, { type: "user", role: "reader" })

    assert_equal "bob@example.test and 1 account Drive doesn’t name",
      receive("mcp__drive__move_file", { "file_id" => "file-secret-1", "folder_id" => "fold-bob-7" }, "dm-nobody").details.fetch("Who can see that folder")
  end

  test "a Drive move card whose lookup fails says so, is reported, and keeps no bare ids; an id that isn't Drive's is never looked up" do
    drive_connector
    drive_name("file-secret-1", "Tax return 2026.pdf")
    stub_request(:get, "#{DRIVE}/files/fold-gone-6").with(query: hash_including({})).to_return(status: 404, body: { error: { message: "File not found: fold-gone-6" } }.to_json)
    missing = nil
    assert_error_reported(DurableAssistants::Google::Error) do
      missing = receive("mcp__drive__move_file", { "file_id" => "file-secret-1", "folder_id" => "fold-gone-6" }, "dm-missing")
    end
    assert missing.approvable?
    assert_equal "Move this file?", missing.approval_title
    assert_equal "Couldn’t read this file or the folder, so their names and who can see the folder aren’t shown.", missing.preview.fetch("unavailable")
    assert_equal({}, missing.details)
    assert_not_includes shown(missing), "fold-gone-6"
    assert_not_includes shown(missing), "file-secret-1"

    odd = receive("mcp__drive__move_file", { "file_id" => "../file", "folder_id" => "fold' or 'x" }, "dm-odd")
    assert_equal "Move this file?", odd.approval_title
    assert_equal "Couldn’t read this file or the folder, so their names and who can see the folder aren’t shown.", odd.preview.fetch("unavailable")
    assert_not_requested :get, %r{/files/\.\./}
  end

  # Rebuilds #1205: three preview lookups dropped a failure without a trace. Each card still shows what it can.
  test "a Google calendar's name that won't load is reported once for the outage, and again after it recovers" do
    cal = @user.mcp_servers.create!(name: "calendar", url: "https://calendarmcp.googleapis.com/mcp",
      oauth_tokens: { "access_token" => "tok", "expires_at" => 1.hour.from_now.to_i }, tools: McpServer::Google.listing(:calendar))
    make_core(@agent, cal)
    stub_request(:get, "#{CALENDAR}/calendars/cal-1/events/evt-1").to_return(json_response(
      id: "evt-1", summary: "Board meeting", start: { dateTime: "2026-12-16T10:00:00-05:00" }, end: { dateTime: "2026-12-16T11:00:00-05:00" }))
    lists = stub_request(:get, "#{CALENDAR}/users/me/calendarList").to_return(status: 500, body: { error: { message: "boom" } }.to_json)
    cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    delete = ->(call_id) { receive("mcp__calendar__delete_event", { "calendar_id" => "cal-1", "event_id" => "evt-1" }, call_id) }

    first = capture_errors { delete.("ge-outage-1") }
    assert_equal [ [ true, cal.id ] ], first.map { [ it[:handled], it[:context][:mcp_server_id] ] }
    assert_nil @conversation.invocations.find_by!(call_id: "ge-outage-1").details["Calendar"]
    assert_empty capture_errors { delete.("ge-outage-2") }, "once for the outage"

    remove_request_stub(lists)
    stub_request(:get, "#{CALENDAR}/users/me/calendarList").to_return(json_response(items: [ { id: "cal-1", summary: "Family" } ]))
    delete.("ge-recover")
    stub_request(:get, "#{CALENDAR}/users/me/calendarList").to_return(status: 500, body: { error: { message: "boom2" } }.to_json)
    assert_equal 1, capture_errors { delete.("ge-outage-3") }.size, "a new outage reports again"
  ensure
    Rails.cache = cache if cache
  end

  test "a CalDAV list name that won't load is reported, and the card keeps the item's own title" do
    caldav_put "calendar", "evt-list-500", +"BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nUID:evt-list-500\r\nSUMMARY:Dentist\r\nDTSTART:20261220T150000Z\r\nDTEND:20261220T160000Z\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
    stub_request(:propfind, "#{CaldavTestHelper::URL}/agent-1/").to_return(status: 500, body: "secret-propfind-500")

    reports = capture_errors { receive("calendar_delete", { "list" => "calendar", "id" => "evt-list-500" }, "cal-list-500") }

    lookup = reports.select { it[:error].message.start_with?("Calendar list lookup failed") }
    assert_equal 1, lookup.size
    assert_equal [ "Calendar list lookup failed (DurableAssistants::Caldav::Error)", { agent_id: @agent.id } ],
      [ lookup.sole[:error].message, lookup.sole[:context].except(:rails, :job) ]
    assert_equal "Dentist", @conversation.invocations.find_by!(call_id: "cal-list-500").details.fetch("Title")
  end

  test "a Campfire room's name that won't load is reported, naming neither the room nor the server's words" do
    @agent.update!(tool_names: @agent.tool_names + %w[ campfire_delete_room ])
    @agent.create_campfire_bot!(bot_key: "1-abc", confirmed_at: Time.current, rooms: {})
    stub_request(:get, "https://chat.example.com/session/new").to_return(status: 500, body: "secret-campfire-500")

    reports = with_setting(:app, :campfire, true) do
      with_setting(:campfire, :url, "https://chat.example.com") do
        with_setting(:campfire, :admin_email, "admin@example.com") do
          with_setting(:campfire, :admin_password, "correct-horse") do
            capture_errors { receive("campfire_delete_room", { "room" => 999 }, "room-err") }
          end
        end
      end
    end

    assert_equal 1, reports.size
    assert_equal({ agent_id: @agent.id }, reports.sole[:context].except(:rails, :job))
    assert_match(/\ACampfire room preview lookup failed \(DurableAssistants::Campfire::\w+\)\z/, reports.sole[:error].message)
    assert_equal "Couldn’t read this Campfire room, so its details aren’t shown.",
      @conversation.invocations.find_by!(call_id: "room-err").preview.fetch("unavailable")
  end

  private
    def capture_errors
      reported = []
      subscriber = Struct.new(:events) do
        def report(error, handled:, severity:, context:, source: nil) = events << { error:, handled:, severity:, context: }
      end.new(reported)
      Rails.error.subscribe(subscriber)
      yield
      reported
    ensure
      Rails.error.unsubscribe(subscriber)
    end

    def drive_connector
      stub_request(:get, "#{DRIVE}/about").with(query: { fields: "user(emailAddress)" }).to_return(json_response(user: { emailAddress: "maya@example.test" }))
      make_core(@agent, @user.mcp_servers.create!(name: "drive", url: "https://drivemcp.googleapis.com/mcp/v1",
        oauth_tokens: { "access_token" => "tok", "expires_at" => 1.hour.from_now.to_i }, tools: McpServer::Google.listing(:drive)))
    end

    def drive_name(id, name)
      stub_request(:get, "#{DRIVE}/files/#{id}").with(query: { fields: "name", supportsAllDrives: "true" }).to_return(json_response(name: name))
    end

    def drive_permissions(id, *permissions, next_page: nil)
      stub_request(:get, "#{DRIVE}/files/#{id}/permissions").with(query: hash_including(supportsAllDrives: "true"))
        .to_return(json_response({ permissions: permissions, nextPageToken: next_page }.compact))
    end

    # What the card says to a person, not its ids, times or version digest, which may hold any digits.
    def shown(invocation) = Invocation::Card.new(invocation).as_json.slice(:agent, :title, :recipients, :fields, :note).tap { assert_equal 5, it.size }.to_json

    def receive(tool, arguments, call_id)
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation, task_id: 7, call_id: call_id, tool: tool, arguments: arguments, digest: payload[:digest])
      @conversation.invocations.find_by!(call_id: call_id).tap do |invocation|
        perform_enqueued_jobs(only: InvocationPreviewJob) if invocation.awaiting_person?
        invocation.reload
      end
    end

    def json_response(body)
      { status: 200, headers: { "Content-Type" => "application/json" }, body: body.to_json }
    end
end
