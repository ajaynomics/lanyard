require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/caldav_test_helper"
require_relative "../test_helpers/email_test_helper"

class CalendarReplyTest < ActiveSupport::TestCase
  include AgentTestHelper
  include CaldavTestHelper
  include EmailTestHelper

  teardown do
    remove_caldav if defined?(@caldav_items)
    remove_email_settings
  end

  test "unparseable calendar parts report the parse error while returning nil" do
    mail = Mail.new do
      from "guest@example.com"
      to "agent@example.com"
      subject "Re: Invite"
      content_type "text/calendar; charset=UTF-8; method=REPLY"
      body "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nDTSTART;VALUE=DATE:not-a-date\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
    end

    report = assert_error_reported(Icalendar::Values::Date::FormatError) do
      assert_nil CalendarReply.in(mail)
    end
    assert report.handled?
  end

  test "CalDAV errors during apply report the status while returning the fallback line" do
    install_email_settings
    install_caldav(username: "agent-1", password: "app-password")
    agent = create_user(name: "Maya").agents.sole
    agent.update!(caldav_username: "agent-1", caldav_password: "app-password")

    organizer = agent.email_address
    caldav_put("calendar", "ev-1", <<~ICS.gsub("\n", "\r\n"))
      BEGIN:VCALENDAR
      VERSION:2.0
      PRODID:-//Lanyard//Test//EN
      BEGIN:VEVENT
      UID:ev-1@example.com
      DTSTART:20261124T200000Z
      DTEND:20261124T210000Z
      ORGANIZER:mailto:#{organizer}
      ATTENDEE;RSVP=TRUE:mailto:guest@example.net
      SUMMARY:Site visit
      END:VEVENT
      END:VCALENDAR
    ICS
    stub_request(:put, "#{CaldavTestHelper::URL}/agent-1/calendar/ev-1.ics").to_return(status: 400, body: "Rejected")

    raw = <<~MAIL.gsub("\n", "\r\n")
      Authentication-Results: mx.google.com; dkim=pass header.d=example.net
      Received: from outbound.example.net by mx.google.com; Thu, 19 Nov 2026 14:29:00 +0000
      From: guest@example.net
      To: #{organizer}
      Subject: Accepted: Site visit
      Content-Type: text/calendar; charset=UTF-8; method=REPLY

      BEGIN:VCALENDAR
      VERSION:2.0
      METHOD:REPLY
      BEGIN:VEVENT
      UID:ev-1@example.com
      ORGANIZER:mailto:#{organizer}
      ATTENDEE;PARTSTAT=ACCEPTED:mailto:guest@example.net
      SUMMARY:Site visit
      END:VEVENT
      END:VCALENDAR
    MAIL
    reply = CalendarReply.in(Mail.new(raw))

    line = nil
    report = assert_error_reported(DurableAssistants::Caldav::Error) do
      line = reply.apply(agent, source: :gmail)
    end

    assert report.handled?
    assert_equal 400, report.error.status
    assert_equal({ agent_id: agent.id }, report.context.slice(:agent_id))
    assert_includes line, "would not take the change"
  end
end
