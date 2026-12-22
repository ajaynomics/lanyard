require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/caldav_test_helper"
require_relative "../test_helpers/passbolt_test_helper"

class EventOnlyCalendarTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, CaldavTestHelper, PassboltTestHelper

  SERVER = "https://calendar.example.com"
  WORK = "#{SERVER}/calendars/work/"
  FIELD = "Field calendar sign-in"
  TAG = '"etag-one"'

  setup do
    install_fake_passbolt(name: FIELD, uri: SERVER)
    @owner = create_user(name: "Owner")
    @agent = @owner.agents.sole
    @agent.create_calendar_server!(vault_entry: FIELD, collection_urls: "#{WORK}\n#{SERVER}/team/second/\n")
    @client = @agent.reload.caldav
    @get = stub_request(:get, "#{WORK}example.ics").to_return(status: 200, headers: { "ETag" => TAG }, body: event.to_ical)
  end

  teardown do
    remove_fake_passbolt
    remove_caldav
  end

  test "each pin is an event list; unknown lists, tasks and ambiguous item names never make a request" do
    assert_equal [ [ "work", [ "events" ] ], [ "second", [ "events" ] ] ], @client.lists.map { it.values_at(:list, :kinds) }
    assert_not @agent.alarm_calendar?
    assert_empty Agent::Alarm.due(@agent, from: 1.day.ago, to: Time.current)
    [ -> { @client.items("unknown", "events") }, -> { @client.items("work", "tasks") },
      -> { @client.item("work", "x%2fexample") }, -> { @client.item("work", "../../principal") } ].each do |call|
      assert_equal 403, assert_raises(DurableAssistants::Caldav::Error, &call).status
    end
    unlisted = assert_raises(DurableAssistants::Caldav::Unlisted) { @client.items("unknown", "events") }
    assert_equal [ 403, "That calendar is not in the owner's list." ], [ unlisted.status, unlisted.message ]
    assert_not_requested @get
    assert_not_includes passbolt_calls, "get resource"
  end

  test "the restricted account never falls back to the install calendar" do
    install_caldav(username: "agent-1", password: "app-password")
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password")
    remove_fake_passbolt
    assert_equal %w[ work second ], @agent.reload.caldav.lists.pluck(:list)
    assert_equal 403, assert_raises(DurableAssistants::Caldav::Error) { @agent.caldav.items("calendar", "events") }.status
    assert_not_requested :any, /#{Regexp.escape(CaldavTestHelper::URL)}/
  end

  test "the existing vault hostname check still refuses another host before HTTP" do
    remove_fake_passbolt
    install_fake_passbolt(name: FIELD, uri: "https://another.example.org")
    assert_raises(DurableAssistants::Caldav::Error) { @client.item("work", "example") }
    assert_not_requested @get
  end

  test "guest-free create, update and delete send the distinct preconditions to the pinned item only" do
    get_tag, stored = @client.item("work", "example")
    assert_equal TAG, get_tag
    assert_equal "Ordinary event", stored.events.sole.summary.to_s
    create = stub_request(:put, "#{WORK}new.ics").with(headers: { "If-None-Match" => "*" }).to_return(status: 201)
    update = stub_request(:put, "#{WORK}example.ics").with(headers: { "If-Match" => TAG }).to_return(status: 204)
    delete = stub_request(:delete, "#{WORK}example.ics").with(headers: { "If-Match" => TAG }).to_return(status: 204)
    @client.put("work", "new", event)
    @client.put("work", "example", event, etag: get_tag)
    @client.delete("work", "example", get_tag)
    assert_requested create, times: 1
    assert_requested update, times: 1
    assert_requested delete, times: 1
  end

  test "stale, weak, repeated, wildcard and missing validators refuse writes" do
    [ '"old"', 'W/"etag-one"', "*", nil, '"etag-one", "other"' ].each do |bad|
      assert_equal 412, assert_raises(DurableAssistants::Caldav::Error) { @client.delete("work", "example", bad) }.status
    end
    stub_request(:get, "#{WORK}example.ics").to_return(status: 200, headers: { "ETag" => [ TAG, TAG ] }, body: event.to_ical)
    untrusted, = @client.item("work", "example")
    assert_equal "", untrusted
    assert_equal 412, assert_raises(DurableAssistants::Caldav::Error) { @client.put("work", "example", event, etag: untrusted) }.status
    assert_not_requested :put, "#{WORK}example.ics"
    assert_not_requested :delete, "#{WORK}example.ics"
  end

  test "report accepts only canonical in-collection hrefs and successful DAV properties" do
    good = event.to_ical
    entries = [ item("#{WORK}one.ics", TAG, good), item("/calendars/work/two.ics", TAG, good),
      item("https://wrong.example/calendars/work/foreign.ics", TAG, good), item("/calendars/work/%65ncoded.ics", TAG, good),
      item("/calendars/work/sub/folder.ics", TAG, good), item("/calendars/work/query.ics?q=1", TAG, good),
      item("/calendars/work/bad-status.ics", TAG, good).sub("200 OK", "404 Not Found") ]
    report = stub_request(:report, WORK).with(headers: { "Depth" => "1" }).to_return(multistatus(entries))
    assert_equal %w[ one two ], @client.items("work", "events").map(&:first)
    assert_requested report, times: 1
    assert_not_requested @get
  end

  test "strict reports refuse the whole result when one row is outside the pin or incomplete" do
    good = item("/calendars/work/one.ics", TAG, event.to_ical)
    second = item("/calendars/work/two.ics", TAG, event.to_ical)
    invalid = [ second.sub("/calendars/work/", "/team/second/"), second.sub("200 OK", "404 Not Found"),
      second.gsub("C:calendar-data", "calendar-data"), second.sub("<response>", "<response xmlns=\"urn:other\">") ]
    @client.strict_reads!
    invalid.each do |row|
      stub_request(:report, WORK).to_return(multistatus([ good, row ]))
      assert_raises(DurableAssistants::Caldav::Error) { @client.items("work", "events") }
    end
    stub_request(:report, WORK).to_return(multistatus([]))
    assert_empty @client.items("work", "events")
    assert_requested :report, WORK, times: invalid.size + 1
    assert_not_requested @get
  end

  test "the owner can save pins; malformed pins are refused and a workspace member cannot change them" do
    workspace = Workspace.create!(name: "Group")
    workspace.memberships.create!(user: @owner, role: "owner")
    @agent = @owner.start_agent("Assistant", workspace:)
    @agent.create_calendar_server!(vault_entry: FIELD, collection_urls: "#{WORK}\n#{SERVER}/team/second/\n")
    sign_in_via_ajent(subject: "sub-owner", email: @owner.email, name: @owner.name)
    endpoint = agent_calendar_server_path(@agent)
    patch endpoint, params: { calendar_server: { vault_entry: FIELD, collection_urls: "#{SERVER}/calendars/%2e/" } }
    assert_response :unprocessable_entity
    assert_equal [ WORK, "#{SERVER}/team/second/" ], @agent.calendar_server.reload.pinned_collections
    patch endpoint, params: { calendar_server: { vault_entry: FIELD, collection_urls: "#{WORK}\n#{SERVER}/new/" } }
    assert_redirected_to agent_channels_path(@agent)
    assert_equal [ WORK, "#{SERVER}/new/" ], @agent.calendar_server.reload.pinned_collections
    member = create_user(name: "Member")
    workspace.memberships.create!(user: member, role: "member")
    sign_in_via_ajent(subject: "sub-member", email: member.email, name: member.name)
    patch endpoint, params: { calendar_server: { vault_entry: FIELD, collection_urls: "#{SERVER}/not-allowed/" } }
    assert_response :not_found
    assert_equal [ WORK, "#{SERVER}/new/" ], @agent.calendar_server.reload.pinned_collections
  end

  test "blank lines between pins are dropped, and an emptied box makes the server a whole calendar account again" do
    sign_in_via_ajent(subject: "sub-owner", email: @owner.email, name: @owner.name)
    endpoint = agent_calendar_server_path(@agent)

    patch endpoint, params: { calendar_server: { vault_entry: FIELD, collection_urls: "\n#{WORK}\n  \n#{SERVER}/new/\n\n" } }
    assert_redirected_to agent_channels_path(@agent)
    assert_equal [ WORK, "#{SERVER}/new/" ], @agent.calendar_server.reload.pinned_collections

    patch endpoint, params: { calendar_server: { url: "#{SERVER}/dav/owner/", vault_entry: FIELD, collection_urls: " \n" } }
    assert_redirected_to agent_channels_path(@agent)
    server = @agent.calendar_server.reload
    assert_not server.event_only?
    assert_equal "#{SERVER}/dav/owner/", server.url
  end

  test "a pin that is not exactly one plain HTTPS collection address is refused" do
    sign_in_via_ajent(subject: "sub-owner", email: @owner.email, name: @owner.name)
    [ "http://calendar.example.com/calendars/home/", "https:///calendars/home/", "https://Calendar.example.com/calendars/home/",
      "https://maya@calendar.example.com/calendars/home/", "https://calendar.example.com/calendars/home/?all=1",
      "https://calendar.example.com/calendars/home/#top", "https://calendar.example.com:443/calendars/home/",
      "https://calendar.example.com/calendars/my home/" ].each do |pin|
      patch agent_calendar_server_path(@agent), params: { calendar_server: { vault_entry: FIELD, collection_urls: pin } }
      assert_response :unprocessable_entity, pin
      assert_equal [ WORK, "#{SERVER}/team/second/" ], @agent.calendar_server.reload.pinned_collections, pin
    end
  end

  test "the agent's own plain event still updates after the server adds its own X- properties" do
    stub_request(:get, "#{WORK}example.ics").to_return(status: 200, headers: { "ETag" => TAG }, body: decorated)
    get_tag, stored = @client.item("work", "example")
    stored.events.sole.summary = "Moved event"
    update = stub_request(:put, "#{WORK}example.ics").with(headers: { "If-Match" => TAG }, body: /SUMMARY:Moved event/)
      .to_return(status: 204)
    @client.put("work", "example", stored, etag: get_tag)
    assert_requested update, times: 1
  end

  test "the agent's own plain event still deletes after the server adds its own X- properties" do
    stub_request(:get, "#{WORK}example.ics").to_return(status: 200, headers: { "ETag" => TAG }, body: decorated)
    delete = stub_request(:delete, "#{WORK}example.ics").with(headers: { "If-Match" => TAG }).to_return(status: 204)
    @client.delete("work", "example", TAG)
    assert_requested delete, times: 1
  end

  test "server X- properties never let guests, organizers, alarms, attachments, unknown or look-alike names through" do
    [ "ATTENDEE;CN=Example Guest:mailto:guest@caldav.example.test\r\n",
      "ORGANIZER:mailto:host@caldav.example.test\r\n",
      "XATTENDEE:mailto:guest@caldav.example.test\r\n", "ATTENDEE-X-COPY:mailto:guest@caldav.example.test\r\n",
      "ATTACH:https://caldav.example.test/files/example.pdf\r\n", "EXAMPLE-UNKNOWN:made-up\r\n",
      "BEGIN:VALARM\r\nACTION:DISPLAY\r\nTRIGGER:-PT5M\r\nX-APPLE-DEFAULT-ALARM:FALSE\r\nEND:VALARM\r\n" ].each do |extra|
      body = decorated.sub("END:VEVENT", "#{extra}END:VEVENT")
      stub_request(:get, "#{WORK}example.ics").to_return(status: 200, headers: { "ETag" => TAG }, body:)
      get_tag, stored = @client.item("work", "example")
      assert_equal 403, assert_raises(DurableAssistants::Caldav::Error) { @client.delete("work", "example", get_tag) }.status
      assert_equal 403, assert_raises(DurableAssistants::Caldav::Error) { @client.put("work", "new", Icalendar::Calendar.parse(body).first) }.status
      assert_equal "Ordinary event", stored.events.sole.summary.to_s
    end
    assert_not_requested :put, %r{#{WORK}}
    assert_not_requested :delete, %r{#{WORK}}
  end

  test "non-strict reports record invalid event data and malformed hrefs via Rails.error.report and keep valid events" do
    good = event.to_ical
    bad_item = item("/calendars/work/broken.ics", TAG, "not a calendar")
    bad_href = item("http://[bad/secret-cal-path", TAG, good)

    stub_request(:report, WORK).to_return(multistatus([ item("/calendars/work/one.ics", TAG, good), bad_item ]))
    events = nil
    item_report = assert_error_reported(DurableAssistants::Caldav::Error) do
      events = @client.items("work", "events")
    end
    assert item_report.handled
    assert_equal %w[ one ], events.map(&:first)

    stub_request(:report, WORK).to_return(multistatus([ item("/calendars/work/two.ics", TAG, good), bad_href ]))
    href_report = assert_error_reported(URI::InvalidURIError) do
      events = @client.items("work", "events")
    end
    assert href_report.handled
    assert_not_includes href_report.inspect, "secret-cal-path"
    assert_equal %w[ two ], events.map(&:first)
  end

  test "refusing a calendar invite on an event-only calendar names the list, says why, and sends nothing" do
    ActionMailer::Base.deliveries.clear
    @agent.create_mail_account!(address: "desk@mail.example.com", display_name: "Desk", smtp_host: "smtp.mail.example.com", vault_entry: FIELD)
    conversation = create_conversation(@agent)
    args = { "list" => "work", "title" => "Lunch", "start" => "2026-11-20T12:00", "invite" => [ "guest@example.net" ] }
    invocation = conversation.invocations.create!(task_id: "1", call_id: "c-invite-refuse", tool_name: "calendar_save_event",
      digest: "c-invite-refuse", arguments: args, state: "running")

    refusal = assert_raises(Tool::Refusal) { Tool::CalendarSaveEvent.new(invocation).call(**args.symbolize_keys) }
    assert_equal "Couldn’t send that invite on work: that calendar only takes events without guests.", refusal.message
    assert_equal "Couldn't send that invite on work: that calendar only takes events without guests.", DurableAssistants::Voipms.plain(refusal.message)
    assert_empty ActionMailer::Base.deliveries
    assert_not_requested :any, %r{#{SERVER}}
    assert_not_includes passbolt_calls, "get resource"

    guest_body = decorated.sub("SUMMARY:", "ATTENDEE;CN=Guest:mailto:guest@caldav.example.test\r\nSUMMARY:")
    guest_cal = Icalendar::Calendar.parse(guest_body).first
    err_second = assert_raises(DurableAssistants::Caldav::Error) { @client.put("second", "new", guest_cal) }
    assert_equal 403, err_second.status
    assert_equal "Couldn’t send that invite on second: that calendar only takes events without guests.", err_second.message

    alarm_attendee = "BEGIN:VALARM\r\nACTION:EMAIL\r\nTRIGGER:-PT5M\r\nATTENDEE:mailto:guest@caldav.example.test\r\nEND:VALARM\r\n"
    alarm_cal = Icalendar::Calendar.parse(decorated.sub("END:VEVENT", "#{alarm_attendee}END:VEVENT")).first
    err_alarm = assert_raises(DurableAssistants::Caldav::Error) { @client.put("work", "new", alarm_cal) }
    assert_equal 403, err_alarm.status
    assert_equal "This calendar allows only ordinary events without guests, alarms or scheduling to be changed.", err_alarm.message

    stub_request(:get, "#{WORK}example.ics").to_return(status: 200, headers: { "ETag" => TAG }, body: guest_body)
    err_delete = assert_raises(DurableAssistants::Caldav::Error) { @client.delete("work", "example", TAG) }
    assert_equal 403, err_delete.status
    assert_equal "This calendar allows only ordinary events without guests, alarms or scheduling to be changed.", err_delete.message
  end

  test "full_access defaults to false, rejects read_only and HTTP params, and blocks guest mail and alarms" do
    assert_equal false, @agent.calendar_server.reload.full_access
    assert_not @agent.calendar_servers.new(read_only: true, full_access: true, url: "https://ro.example.com/desk/", vault_entry: FIELD).valid?
    sign_in_via_ajent(subject: "sub-owner", email: @owner.email, name: @owner.name)
    patch agent_calendar_server_path(@agent), params: { calendar_server: { vault_entry: FIELD, collection_urls: "#{WORK}\n", full_access: true } }
    assert_equal false, @agent.calendar_server.reload.full_access

    mail = []
    stub_scheduling("#{WORK}invite.ics", invited_event, mail)
    tag, stored = @client.item("work", "invite")
    assert_empty stored.events.sole.alarms
    [ -> { @client.put("work", "invite", Icalendar::Calendar.parse(invited_event).first, etag: tag) },
      -> { @client.delete("work", "invite", tag) } ].each { assert_equal 403, assert_raises(DurableAssistants::Caldav::Error, &it).status }
    assert_empty mail
    assert_not_requested :put, "#{WORK}invite.ics"
    assert_not_requested :delete, "#{WORK}invite.ics"
  end

  test "full_access permits guest edits, alarms and deletes only on pinned lists, while refusing METHOD and non-events" do
    family, school, other = %w[ family class other ].map { "#{SERVER}/calendars/#{it}/" }
    @agent.calendar_server.update!(collection_urls: "#{family}\n#{school}\n", full_access: true)
    client = @agent.reload.caldav
    mail, puts = [], []
    [ "#{family}invite.ics", "#{school}new.ics", "#{other}invite.ics" ].each { stub_scheduling(it, invited_event, mail, puts) }
    stub_request(:report, family).to_return(multistatus([ item("/calendars/family/invite.ics", TAG, invited_event) ]))

    assert_equal 1, client.items("family", "events").sole.last.events.sole.alarms.size
    tag, stored = client.item("family", "invite")
    assert_equal 1, stored.events.sole.alarms.size

    stored.events.sole.summary = "Moved dinner"
    client.put("family", "invite", stored, etag: tag)
    assert_includes puts.last, "SUMMARY:Moved dinner"
    assert_includes puts.last, "BEGIN:VALARM"
    client.put("class", "new", stored)
    client.delete("family", "invite", tag)
    assert_equal [ [ :put, "#{family}invite.ics", [ "mailto:guest@caldav.example.test" ] ],
      [ :put, "#{school}new.ics", [ "mailto:guest@caldav.example.test" ] ],
      [ :delete, "#{family}invite.ics", [ "mailto:guest@caldav.example.test" ] ] ], mail

    [ -> { client.items("other", "events") }, -> { client.item("other", "invite") },
      -> { client.put("other", "invite", stored, etag: tag) }, -> { client.delete("other", "invite", tag) } ].each do |call|
      error = assert_raises(DurableAssistants::Caldav::Error, &call)
      assert_equal 403, error.status
      assert_includes error.message, "not in the owner's list"
    end
    assert_not_requested :any, %r{#{Regexp.escape(other)}}

    with_method = invited_event.sub("VERSION:2.0\r\n", "VERSION:2.0\r\nMETHOD:REQUEST\r\n")
    stub_request(:get, "#{family}m.ics").to_return(status: 200, headers: { "ETag" => TAG }, body: with_method)
    assert_equal 403, assert_raises(DurableAssistants::Caldav::Error) { client.item("family", "m") }.status

    bad_attendee = invited_event.sub("END:VEVENT", "ATTENDEE;FOO=x:mailto:g@caldav.example.test\r\nEND:VEVENT")
    bad_attendee_error = assert_raises(DurableAssistants::Caldav::Error) { client.put("family", "x", Icalendar::Calendar.parse(bad_attendee).first) }
    assert_equal 403, bad_attendee_error.status
    assert_equal "This calendar allows only events, without methods, attachments or non-event items.", bad_attendee_error.message

    ([ with_method,
      invited_event.sub("END:VEVENT", "ATTACH:https://caldav.example.test/a.pdf\r\nEND:VEVENT") ] +
      %w[ VTODO VFREEBUSY VJOURNAL ].map { invited_event.sub("END:VCALENDAR", "BEGIN:#{it}\r\nUID:u\r\nDTSTAMP:20261120T220000Z\r\nEND:#{it}\r\nEND:VCALENDAR") }).each do |bad|
      assert_equal 403, assert_raises(DurableAssistants::Caldav::Error) { client.put("family", "x", Icalendar::Calendar.parse(bad).first) }.status
    end
    assert_not_requested :put, "#{family}x.ics"
    assert_equal 3, mail.size
  end

  # A list the owner never pinned is the agent's slip, not a fault: it hears why, and nothing is reported (GlitchTip
  # 2565-2568, 2536).
  test "an unlisted calendar is a plain refusal to a read, a delete and its card, and reports nothing" do
    @agent.create_mail_account!(address: "desk@mail.example.com", display_name: "Desk", smtp_host: "smtp.mail.example.com", vault_entry: FIELD)
    find = calendar_tool(Tool::CalendarFind, "c-find", "kind" => "events", "list" => "other")
    delete = calendar_tool(Tool::CalendarDelete, "c-delete", "list" => "other", "id" => "example")

    assert_no_error_reported do
      assert_equal "That calendar is not in the owner's list.", assert_raises(Tool::Refusal) { find.call(kind: "events", list: "other") }.message
      assert_equal [ "Delete this calendar item?", "Couldn’t read this calendar item, so its details aren’t shown." ],
        delete.preview.values_at("title", "unavailable")
      assert_empty delete.recipients
      # A plain refusal, unreported. A CI run once gave Caldav::Combined#client's words here, not Unlisted's (open).
      assert_raises(Tool::Refusal) { delete.call(list: "other", id: "example") }
    end
    assert_not_requested :any, %r{#{SERVER}}
  end

  # A pinned calendar's item gone is Caldav::NotFound, as the agent's own server's is (#1505): the delete card and
  # the guest read report nothing, and a save that may have landed reads it back as not landed.
  test "an item gone from a pinned list is NotFound, and its delete card and guest read report nothing" do
    @agent.create_mail_account!(address: "desk@mail.example.com", display_name: "Desk", smtp_host: "smtp.mail.example.com", vault_entry: FIELD)
    stub_request(:get, "#{WORK}gone.ics").to_return(status: 404)
    assert_equal 404, assert_raises(DurableAssistants::Caldav::NotFound) { @client.item("work", "gone") }.status

    delete = calendar_tool(Tool::CalendarDelete, "c-gone", "list" => "work", "id" => "gone")
    assert_no_error_reported do
      assert_equal "Couldn’t read this calendar item, so its details aren’t shown.", delete.preview.fetch("unavailable")
      assert_empty delete.recipients
    end
  end

  test "any other calendar fault on a pinned list is still reported, by the delete card and the guest read" do
    @agent.create_mail_account!(address: "desk@mail.example.com", display_name: "Desk", smtp_host: "smtp.mail.example.com", vault_entry: FIELD)
    stub_request(:get, "#{WORK}down.ics").to_return(status: 503)
    delete = calendar_tool(Tool::CalendarDelete, "c-down", "list" => "work", "id" => "down")

    assert_error_reported(DurableAssistants::Caldav::Error) { delete.preview }
    assert_error_reported(RuntimeError) { delete.recipients }
  end

  # GlitchTip 2565-2569: the needs-you card's title asks calendar_delete who it will mail (Tool::Inviting#stored_event),
  # which read the unlisted calendar and reported it on every draw. At 1828cf0c1 this reports a RuntimeError.
  test "a pending delete on an unlisted calendar draws its needs-you card and reports nothing; a server fault still reports" do
    @agent.create_mail_account!(address: "desk@mail.example.com", display_name: "Desk", smtp_host: "smtp.mail.example.com", vault_entry: FIELD)
    conversation = create_conversation(@agent)

    assert_no_error_reported do
      pending_delete(conversation, "c-card", "other")
      assert_includes needs_you(conversation), "Delete this calendar item?"
    end

    conversation.invocations.destroy_all
    stub_request(:get, "#{WORK}down.ics").to_return(status: 503)
    assert_error_reported(RuntimeError) { pending_delete(conversation, "c-card-down", "work", "down") and needs_you(conversation) }
  end

  private
    def pending_delete(conversation, call_id, list, id = "example")
      conversation.invocations.create!(task_id: "1", call_id:, tool_name: "calendar_delete", digest: call_id,
        arguments: { "list" => list, "id" => id }, state: "awaiting_person", expires_at: 1.hour.from_now)
    end

    def needs_you(conversation) = ApplicationController.render(partial: "conversations/needs_you", locals: { conversation: })

    def calendar_tool(tool, call_id, arguments)
      invocation = create_conversation(@agent).invocations.create!(task_id: "1", call_id:, tool_name: tool.tool_name,
        digest: call_id, arguments:, state: "running")
      tool.new(invocation)
    end

    def stub_scheduling(url, body, mail, puts = [])
      stub_request(:get, url).to_return(status: 200, headers: { "ETag" => TAG }, body:)
      stub_request(:put, url).to_return { |r| puts << r.body; record_mail(mail, :put, url, r.body); { status: r.headers["If-Match"] ? 204 : 201 } }
      stub_request(:delete, url).to_return { record_mail(mail, :delete, url, body); { status: 204 } }
    end

    def record_mail(mail, verb, url, ical)
      lines = ical.gsub(/\r?\n[ \t]/, "").split(/\r?\n/)
      return unless lines.any? { it.start_with?("ORGANIZER") }
      to = lines.select { it.start_with?("ATTENDEE") && !it.match?(/;SCHEDULE-AGENT=(?:CLIENT|NONE)\b/i) }.filter_map { it[/mailto:[^\r\n;]+/i] }
      mail << [ verb, url, to ] if to.any?
    end

    def invited_event
      [ "BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//Example//caldav.example.test//EN", "BEGIN:VEVENT", "UID:invite",
        "DTSTAMP:20261120T220000Z", "DTSTART:20261120T230000Z", "SUMMARY:Family dinner", "ORGANIZER;CN=Host:mailto:host@caldav.example.test",
        "ATTENDEE;CN=Guest;ROLE=REQ-PARTICIPANT;PARTSTAT=NEEDS-ACTION;RSVP=TRUE;SCHEDULE-AGENT=SERVER;SCHEDULE-STATUS=1.2:mailto:guest@caldav.example.test",
        "REQUEST-STATUS:2.0;Success", "BEGIN:VALARM", "ACTION:DISPLAY", "TRIGGER;RELATED=START:-PT15M", "DESCRIPTION:Reminder", "END:VALARM",
        "END:VEVENT", "END:VCALENDAR", "" ].join("\r\n")
    end

    def event
      Icalendar::Calendar.new.tap do |calendar|
        calendar.event do |entry|
          entry.uid = "example"
          entry.summary = "Ordinary event"
          entry.dtstart = Icalendar::Values::DateTime.new("20261120T230000Z")
        end
      end
    end

    def decorated
      [ "BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//Example Server//caldav.example.test//EN",
        "X-WR-CALNAME:Example list", "X-APPLE-CALENDAR-COLOR:#123456", "BEGIN:VEVENT", "UID:example",
        "DTSTAMP:20261120T220000Z", "DTSTART:20261120T230000Z", "SUMMARY:Ordinary event",
        "X-APPLE-TRAVEL-ADVISORY-BEHAVIOR:AUTOMATIC", "X-SOMETHING-SERVER-ID:made-up-0001",
        "X-APPLE-STRUCTURED-LOCATION;VALUE=URI;X-ADDRESS=1 Example Way;X-TITLE=Example Hall:geo:0.0,0.0",
        "END:VEVENT", "END:VCALENDAR", "" ].join("\r\n")
    end
end
