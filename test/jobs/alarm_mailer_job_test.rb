require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/caldav_test_helper"
require_relative "../test_helpers/fake_mail_server"
require_relative "../test_helpers/passbolt_test_helper"

# A due alarm on an event or a task in a list the agent's own account owns
# is mailed to the agent's own address from the install's do-not-reply
# address (docs/calendar.md, "Alarms on its own lists"): one message an
# alarm, once, however many runs see it, and one for those missed while
# nothing ran. A list merely shared with the account, a server it only reads
# and its linked calendar are their own owner's, not this agent's.
#
# The CalDAV server (WebMock, shaped as Radicale and SabreDAV answer) is the
# only stand-in; the jobs, the client and the mailer run for real.
class AlarmMailerJobTest < ActiveJob::TestCase
  include AgentTestHelper
  include CaldavTestHelper
  include PassboltTestHelper

  DUE = "20261119T193000Z".freeze # 14:30 in Toronto
  ALARM = Time.utc(2026, 11, 19, 19, 15) # fifteen minutes before it is due

  setup do
    install_caldav
    @agent = create_user(name: "Alice", email: "operator@example.com").agents.sole
    @agent.update!(time_zone: "Eastern Time (US & Canada)", caldav_username: "agent-1", caldav_password: "app-password",
      alarms_read_until: ALARM - 1.day)
    @conversation = create_conversation(@agent)
    ActionMailer::Base.deliveries.clear
  end

  teardown do
    remove_fake_passbolt
    remove_caldav
  end

  test "an alarm on a task in a list its own account owns is mailed to it once, from the do-not-reply address" do
    caldav_put("tasks", "plumber", task_ics(summary: "Call the plumber", notes: "Ask about the tap"))

    travel_to(ALARM + 30.seconds) { sweep }
    travel_to(ALARM + 3.minutes) { sweep }

    mail = mails.sole
    assert_equal [ "no-reply@agents.example" ], mail.from
    assert_equal [ "#{@agent.email_name}@agents.example" ], mail.to
    assert_equal "Reminder: Call the plumber", mail.subject
    assert_match "Ask about the tap", mail.body.to_s
    assert_match "Due 2026-11-19 14:30 EST (19:30Z). It is task plumber on your tasks list.", mail.body.to_s
    assert_match(/\A<alarm\.#{@agent.id}\.\h{32}@agents\.example>\z/, "<#{mail.message_id}>")
  end

  # Its own server is events-only (docs/calendar.md, "Event-only collections"), which keeps no alarm:
  # its alarms are on the install's account beside it, and the clock reads them there.
  test "an agent whose own server is events-only has a one-off alarm on the install's account mailed, and that server is never asked" do
    install_fake_passbolt(name: "Events sign-in", uri: "https://events.example.test")
    @agent.create_calendar_server!(vault_entry: "Events sign-in", collection_urls: "https://events.example.test/calendars/work/\n")
    caldav_put("tasks", "plumber", task_ics(summary: "Call the plumber", notes: "Ask about the tap"))

    travel_to(ALARM + 30.seconds) { sweep }

    assert_equal "Reminder: Call the plumber", mails.sole.subject
    assert_not_requested :any, %r{\Ahttps://events\.example\.test}
  end

  test "a task due with no alarm of its own is mailed at its due time, once, from the do-not-reply address" do
    caldav_put("tasks", "rent", task_ics(summary: "Pay the rent", notes: "Landlord's account", trigger: nil))

    travel_to(Time.utc(2026, 11, 19, 19, 30, 30)) { sweep }
    travel_to(Time.utc(2026, 11, 19, 19, 31, 30)) { sweep }

    mail = mails.sole
    assert_equal [ "no-reply@agents.example" ], mail.from
    assert_equal [ "#{@agent.email_name}@agents.example" ], mail.to
    assert_equal "Reminder: Pay the rent", mail.subject
    assert_match "Due 2026-11-19 14:30 EST (19:30Z)", mail.body.to_s
    assert_match "Landlord's account", mail.body.to_s
  end

  test "a task a phone saved with no alarm (ACTION:NONE) is not mailed, at its due time or by the alarm's own trigger" do
    caldav_put("tasks", "rent", task_ics(summary: "Pay the rent", trigger: nil, extra: never_alarm("TRIGGER;VALUE=DATE-TIME:19760401T005545Z")))
    caldav_put("tasks", "bins", task_ics(summary: "Put the bins out", trigger: nil, extra: never_alarm("TRIGGER;RELATED=END:-PT15M")))

    travel_to(ALARM + 30.seconds) { sweep }
    travel_to(Time.utc(2026, 11, 19, 19, 30, 30)) { sweep }

    assert_empty mails
  end

  test "a task not yet due, with no alarm of its own, is not mailed" do
    caldav_put("tasks", "rent", task_ics(summary: "Pay the rent", trigger: nil))

    travel_to(Time.utc(2026, 11, 19, 19, 29, 30)) { sweep }

    assert_empty mails
  end

  test "an alarm while the agent is busy is mailed all the same" do
    caldav_put("tasks", "plumber", task_ics(summary: "Call the plumber"))
    @conversation.update!(status: "running")

    travel_to(ALARM + 30.seconds) { sweep }

    assert_equal [ "Reminder: Call the plumber" ], mails.map(&:subject)
  end

  test "after a restart across the due time, what it missed in the last seven days comes in one message" do
    caldav_put("tasks", "plumber", task_ics(summary: "Call the plumber"))
    caldav_put("tasks", "bins", task_ics(summary: "Put the bins out", due: "20261119T200000Z"))
    caldav_put("tasks", "stale", task_ics(summary: "Eight days ago", due: "20261111T193000Z"))
    caldav_put("tasks", "rent", task_ics(summary: "Pay the rent", due: "20261113T193000Z"))
    @agent.update!(alarms_read_until: ALARM - 9.days)

    travel_to(ALARM + 2.hours) { sweep }

    mail = mails.sole
    assert_equal "3 missed reminders", mail.subject
    assert_match(/Pay the rent.*Call the plumber.*Put the bins out/m, mail.body.to_s)
    assert_no_match "Eight days ago", mail.body.to_s
  end

  # It may be days late: the job may be done, or the person told, so she looks before she acts.
  test "each missed reminder says when it was due and to check before acting; one on time says neither" do
    caldav_put("tasks", "rent", task_ics(summary: "Pay the rent", due: "20261114T193000Z"))
    caldav_put("tasks", "bins", task_ics(summary: "Put the bins out", due: "20261117T193000Z"))
    caldav_put("tasks", "plumber", task_ics(summary: "Call the plumber"))
    @agent.update!(alarms_read_until: ALARM - 6.days)

    travel_to(ALARM + 30.seconds) { sweep }

    late, due = mails.partition { it.subject == "2 missed reminders" }.map { it.sole.body.to_s }
    [ [ "Pay the rent", "2026-11-14 14:15 EST" ], [ "Put the bins out", "2026-11-17 14:15 EST" ] ].zip(late.split("---")).each do |(title, at), part|
      assert_match "This reminder is late: it was due #{at}", part
      assert_match "It may already have been handled, so check before doing the work or messaging anyone.", part
      assert_match title, part
    end
    assert_match "Call the plumber", due
    assert_no_match(/late|already have been handled/, due)
  end

  # A daily reminder missed for five days is one thing to do, not five.
  test "of a repeating alarm's missed times only the newest is mailed, each alarm on an item apart" do
    caldav_put("tasks", "pills", task_ics(summary: "Take the pills", due: "20261110T193000Z", extra: "RRULE:FREQ=DAILY"))
    caldav_put("calendar", "review", event_ics(summary: "Review", start: ":20261110T170000Z", finish: ":20261110T180000Z", extra: "RRULE:FREQ=DAILY",
      trigger: "TRIGGER:-PT15M\nEND:VALARM\nBEGIN:VALARM\nACTION:DISPLAY\nDESCRIPTION:Hour before\nTRIGGER:-PT1H"))
    @agent.update!(alarms_read_until: ALARM - 5.days)

    travel_to(ALARM + 3.hours) { sweep }

    mail = mails.sole
    assert_equal "3 missed reminders", mail.subject
    assert_equal [ "2026-11-19 11:00 EST", "2026-11-19 11:45 EST", "2026-11-19 14:15 EST" ], mail.body.to_s.scan(/it was due (.+? EST)/).flatten
  end

  test "a repeating alarm due now is mailed alone, without the times it missed before" do
    caldav_put("tasks", "pills", task_ics(summary: "Take the pills", due: "20261110T193000Z", extra: "RRULE:FREQ=DAILY"))
    @agent.update!(alarms_read_until: ALARM - 5.days + 1.minute)

    travel_to(ALARM + 30.seconds) { sweep }
    travel_to(ALARM + 90.seconds) { sweep }

    assert_equal [ "Reminder: Take the pills" ], mails.map(&:subject)
  end

  # A block of days: every alarm due in it, not the last day's alone.
  test "a mail server that refuses for two days loses no alarm due meanwhile, and mails each once when it takes mail again" do
    caldav_put("tasks", "first", task_ics(summary: "First hour"))
    caldav_put("tasks", "last", task_ics(summary: "Second day", due: "20261121T180000Z"))
    @agent.update!(alarms_read_until: ALARM - 1.minute)

    [ 0, 1, 23, 25, 47 ].each { |hours| travel_to(ALARM + hours.hours + 30.seconds) { with_smtp_down { sweep } } }
    assert_empty mails
    travel_to(ALARM + 48.hours) { sweep }
    travel_to(ALARM + 48.hours + 1.minute) { sweep }

    assert_match(/First hour.*Second day/m, mails.sole.body.to_s)
  end

  test "a send that fails is mailed by the next read, and the next run sends nothing more" do
    caldav_put("tasks", "plumber", task_ics(summary: "Call the plumber"))

    travel_to(ALARM + 30.seconds) { with_smtp_down { sweep } }
    assert_empty mails
    travel_to(ALARM + 90.seconds) { sweep }
    travel_to(ALARM + 150.seconds) { sweep }

    assert_equal [ "Reminder: Call the plumber" ], mails.map(&:subject)
  end

  test "one alarm on two occurrences is mailed for each; a retry after a failed send mails neither again" do
    caldav_put("tasks", "stretch", task_ics(summary: "Stretch", extra: "RRULE:FREQ=MINUTELY;INTERVAL=5;COUNT=3"))
    @agent.update!(alarms_read_until: ALARM - 1.minute)

    travel_to(ALARM + 5.minutes + 30.seconds) { with_mail_server_taking(1) { sweep } }
    travel_to(ALARM + 6.minutes + 30.seconds) { sweep }
    travel_to(ALARM + 7.minutes + 30.seconds) { sweep }

    assert_equal [ "Due 2026-11-19 14:30 EST", "Due 2026-11-19 14:35 EST" ], mails.map { it.body.to_s[/Due [^(]+EST/] }
    assert_equal 2, mails.map(&:message_id).uniq.size, "each occurrence is its own alarm"
  end

  test "a reminder a day before a repeating event keeps its hour across the change of clocks" do
    # Every day at 9:00 in Toronto; on 1 November the clocks go back an hour.
    caldav_put("calendar", "standup", event_ics(summary: "Standup", start: ";TZID=America/Toronto:20261028T090000",
      finish: ";TZID=America/Toronto:20261028T093000", trigger: "TRIGGER:-P1D", extra: "RRULE:FREQ=DAILY;COUNT=10"))
    @agent.update!(alarms_read_until: Time.utc(2026, 10, 31, 12, 50))

    travel_to(Time.utc(2026, 10, 31, 13, 0, 30)) { sweep } # 9:00 EDT, a day before 9:00 EST

    assert_equal [ "Reminder: Standup" ], mails.map(&:subject)
    assert_match "Starts 2026-11-01 09:00 EST (14:00Z)", mails.sole.body.to_s
  end

  test "the alarm read asks for the window's events as stored, not expanded by the server, and a later repeat still fires once" do
    caldav_put("calendar", "standup", event_ics(summary: "Standup", start: ":20261116T193000Z", finish: ":20261116T200000Z", extra: "RRULE:FREQ=DAILY"))

    travel_to(ALARM + 30.seconds) { sweep }
    travel_to(ALARM + 90.seconds) { sweep }

    assert_equal [ "Reminder: Standup" ], mails.map(&:subject)
    assert_match "Starts 2026-11-19", mails.sole.body.to_s
    assert_requested(:report, "#{CaldavTestHelper::URL}/agent-1/calendar/", at_least_times: 1) do |request|
      request.body.include?("<C:time-range ") && !request.body.include?("<C:expand")
    end
    assert_not_requested(:report, "#{CaldavTestHelper::URL}/agent-1/calendar/") { it.body.include?("<C:expand") }
  end

  test "the alarm read asks the server for open tasks only, skipping completed history while keeping statusless and undated tasks" do
    3.times { |n| caldav_put("tasks", "done-#{n}", task_ics(summary: "Finished #{n}", due: "20251119T193000Z", status: "COMPLETED", extra: "COMPLETED:20251119T200000Z")) }
    caldav_put("tasks", "statusless", task_ics(summary: "No status", status: nil))
    caldav_put("tasks", "undated", task_ics(summary: "No due date", due: nil, status: nil, extra: "CREATED:20260501T120000Z", trigger: "TRIGGER;VALUE=DATE-TIME:20261119T191500Z"))

    returned = []
    recording = ->(request, response) do
      next unless request.method == :report && request.uri.path.end_with?("/tasks/")
      returned.concat Nokogiri::XML(response.body).remove_namespaces!.xpath("//response/href").map { File.basename(it.text, ".ics") }
    end
    WebMock.after_request(&recording)
    begin
      travel_to(ALARM + 30.seconds) { sweep }
    ensure
      WebMock::CallbackRegistry.callbacks.reject! { it[:block] == recording }
    end

    assert_equal [ "Reminder: No due date", "Reminder: No status" ], mails.map(&:subject).sort
    assert_equal %w[ statusless undated ], returned.sort, "completed tasks must be excluded by the CalDAV REPORT filter rather than returned on every run"
    assert_requested(:report, "#{CaldavTestHelper::URL}/agent-1/tasks/", at_least_times: 1) do |request|
      xml = Nokogiri::XML(request.body).remove_namespaces!
      xml.at_xpath("//comp-filter[@name='VTODO']/prop-filter[@name='COMPLETED']/is-not-defined").present? &&
        xml.at_xpath("//comp-filter[@name='VTODO']/time-range").nil? &&
        xml.at_xpath("//comp-filter[@name='VTODO']/prop-filter[@name='STATUS']").nil?
    end
  end

  test "an all-day event's reminder counts from the start of its day where the agent is" do
    caldav_put("calendar", "birthday", event_ics(summary: "Robin's birthday", start: ";VALUE=DATE:20261120", finish: ";VALUE=DATE:20261121"))
    @agent.update!(alarms_read_until: Time.utc(2026, 11, 20, 4, 40))

    travel_to(Time.utc(2026, 11, 20, 4, 45, 30)) { sweep } # 23:45 the evening before, in Toronto

    assert_match "Starts 2026-11-20, all day", mails.sole.body.to_s
  end

  test "a repeating task skips a day it excludes" do
    caldav_put("tasks", "pills", task_ics(summary: "Take the pills", extra: "RRULE:FREQ=DAILY;COUNT=5\nEXDATE:20261120T193000Z"))
    @agent.update!(alarms_read_until: ALARM + 1.day - 1.minute)

    travel_to(ALARM + 1.day + 30.seconds) { sweep }
    assert_empty mails

    travel_to(ALARM + 2.days + 30.seconds) { sweep }
    assert_match "Due 2026-11-21 14:30 EST", mails.sole.body.to_s
  end

  test "a moved occurrence fires at its new time only, once" do
    caldav_put("calendar", "review", event_ics(summary: "Review", start: ":20261119T193000Z", finish: ":20261119T200000Z",
      extra: "RRULE:FREQ=WEEKLY;COUNT=4", moved: { "20261126T193000Z" => "20261126T213000Z" }))
    @agent.update!(alarms_read_until: ALARM + 1.week - 1.minute)

    travel_to(ALARM + 1.week + 30.seconds) { sweep }
    assert_empty mails, "the occurrence it was moved from"

    travel_to(ALARM + 1.week + 2.hours + 30.seconds) { sweep }
    travel_to(ALARM + 1.week + 2.hours + 90.seconds) { sweep }
    assert_match "Starts 2026-11-26 16:30 EST", mails.sole.body.to_s
  end

  test "an event on the last Friday of each month reminds on that Friday, not every Friday" do
    # ice_cube 0.17 dropped BYSETPOS, so this repeated every Friday.
    caldav_put("calendar", "payday", event_ics(summary: "Payday", start: ":20261127T193000Z", finish: ":20261127T200000Z",
      extra: "RRULE:FREQ=MONTHLY;BYDAY=FR;BYSETPOS=-1"))
    first_friday = Time.utc(2026, 12, 4, 19, 15)
    @agent.update!(alarms_read_until: first_friday - 1.minute)

    travel_to(first_friday + 30.seconds) { sweep }
    assert_empty mails, "4 December is the month's first Friday"

    @agent.update!(alarms_read_until: first_friday + 3.weeks - 1.minute)
    travel_to(first_friday + 3.weeks + 30.seconds) { sweep }
    assert_match "Starts 2026-12-25", mails.sole.body.to_s
  end

  test "an alarm on a list only shared with its account, or on a task done or cancelled, is not mailed" do
    share_caldav_list("robin", title: "Robin's tasks", owner: "/robin/")
    caldav_put("robin", "school", task_ics(summary: "Robin's school run"))
    caldav_put("tasks", "done", task_ics(summary: "Already done", status: "COMPLETED"))
    caldav_put("tasks", "off", task_ics(summary: "Called off", status: "CANCELLED"))

    travel_to(ALARM + 30.seconds) { sweep }

    assert_empty mails
  end

  test "a task naming attendees reaches only the agent it names, at this install" do
    with_mail do
      caldav_put("tasks", "review", task_ics(summary: "Review the draft", attendees: [ "ATTENDEE:MAILTO:#{@agent.email_address.upcase}" ]))
      caldav_put("tasks", "other", task_ics(summary: "Someone else's", attendees: [ "ATTENDEE:mailto:#{@agent.email_name}@other-install.example" ]))
    end

    travel_to(ALARM + 30.seconds) { sweep }

    assert_equal [ "Reminder: Review the draft" ], mails.map(&:subject)
  end

  test "an agent whose calendar server refuses it does not hold up the others" do
    caldav_put("tasks", "plumber", task_ics(summary: "Call the plumber"))
    refused = create_conversation(@agent, durable_id: "13").agent
    refused.update!(time_zone: "UTC", caldav_username: "agent-2", caldav_password: "wrong-password", alarms_read_until: ALARM - 1.day)

    travel_to(ALARM + 30.seconds) { assert_nothing_raised { sweep } }

    assert_equal [ "#{@agent.email_name}@agents.example" ], mails.sole.to
    assert_equal ALARM - 1.day, refused.reload.alarms_read_until, "what it could not read is read next time"
  end

  test "one list the server is too slow to read holds back only its own alarms: another list's are mailed and its read point moves" do
    caldav_put("calendar", "standup", event_ics(summary: "Standup", start: ":20261119T193000Z", finish: ":20261119T200000Z"))
    caldav_put("tasks", "plumber", task_ics(summary: "Call the plumber"))
    slow = stub_request(:report, "#{CaldavTestHelper::URL}/agent-1/calendar/").to_raise(Net::ReadTimeout)

    travel_to(ALARM + 30.seconds) { assert_nothing_raised { sweep } }

    assert_equal [ "Reminder: Call the plumber" ], mails.map(&:subject)
    assert_equal ALARM + 30.seconds, @agent.reload.alarms_read_until
    assert_equal({ "calendar" => (ALARM - 1.day).iso8601(6) }, @agent.alarm_lists_held, "the slow list is read again from where it stopped")

    remove_request_stub(slow)
    travel_to(ALARM + 90.seconds) { sweep }
    travel_to(ALARM + 150.seconds) { sweep }

    assert_equal [ "Reminder: Call the plumber", "Reminder: Standup" ], mails.map(&:subject), "once it answers, what it held back goes, once"
    assert_empty @agent.reload.alarm_lists_held
    assert_equal ALARM + 150.seconds, @agent.alarms_read_until
  end

  test "a list that times out is held before anything is mailed, so a send failing after another list's alarm went skips none of it" do
    caldav_put("calendar", "standup", event_ics(summary: "Standup", start: ":20261119T192800Z", finish: ":20261119T195800Z")) # its alarm at ALARM - 2 minutes
    caldav_put("tasks", "plumber", task_ics(summary: "Call the plumber"))
    caldav_put("tasks", "bins", task_ics(summary: "Put the bins out", due: "20261119T193100Z"))
    @agent.update!(alarms_read_until: ALARM - 5.minutes)
    slow = stub_request(:report, "#{CaldavTestHelper::URL}/agent-1/calendar/").to_raise(Net::ReadTimeout)

    travel_to(ALARM + 90.seconds) { with_mail_server_taking(1) { sweep } }
    assert_equal [ "Reminder: Call the plumber" ], mails.map(&:subject), "the first went, the next send failed"
    assert_equal ALARM, @agent.reload.alarms_read_until

    remove_request_stub(slow)
    travel_to(ALARM + 150.seconds) { sweep }

    assert_equal [ "Reminder: Call the plumber", "Reminder: Standup", "Reminder: Put the bins out" ], mails.map(&:subject)
  end

  test "a list that answers again after the agent's read point moved on never moves the point back" do
    caldav_put("calendar", "standup", event_ics(summary: "Standup", start: ":20261119T193000Z", finish: ":20261119T200000Z"))
    caldav_put("tasks", "plumber", task_ics(summary: "Call the plumber", due: "20261119T212900Z"))
    @agent.update!(alarms_read_until: ALARM + 1.hour, alarm_lists_held: { "calendar" => (ALARM - 1.minute).iso8601(6) })

    travel_to(ALARM + 2.hours) { with_mail_server_taking(1) { sweep } }

    assert_equal [ "1 missed reminder" ], mails.map(&:subject), "the held list's alarm went; the task's send failed"
    assert_equal ALARM + 1.hour, @agent.reload.alarms_read_until, "not back to the held list's older alarm"
  end

  test "an absolute trigger and one before the start fire; a place's alarm and one long gone do not" do
    caldav_put("tasks", "absolute", task_ics(summary: "Absolute", trigger: "TRIGGER;VALUE=DATE-TIME:20261119T191500Z"))
    caldav_put("tasks", "start", task_ics(summary: "From the start", start: DUE, trigger: "TRIGGER;RELATED=START:-PT15M"))
    caldav_put("tasks", "place", place_task_ics)
    @agent.update!(alarms_read_until: ALARM - 1.minute)
    caldav_put("tasks", "stale", task_ics(summary: "Yesterday", due: "20261118T193000Z"))

    travel_to(ALARM + 30.seconds) { sweep }

    assert_equal [ "Reminder: Absolute", "Reminder: From the start" ], mails.map(&:subject).sort
  end

  test "its own calendar server's tasks are mailed; a server it only reads is not" do
    install_fake_passbolt(name: "Desk calendar", uri: OWN_SERVER)
    @agent.create_calendar_server!(url: OWN_SERVER + OWN_HOME, vault_entry: "Desk calendar")
    @agent.calendar_servers.create!(read_only: true, url: OWN_SERVER + READ_ONLY_HOME, vault_entry: "Desk calendar")
    own_server

    travel_to(ALARM + 30.seconds) { sweep }

    assert_equal [ "Reminder: Order the paper" ], mails.map(&:subject)
  end

  test "an agent's first read mails nothing and starts from then" do
    caldav_put("tasks", "plumber", task_ics(summary: "Call the plumber"))
    @agent.update!(alarms_read_until: nil)

    travel_to(ALARM + 30.seconds) { sweep }

    assert_empty mails
    assert_equal ALARM + 30.seconds, @agent.reload.alarms_read_until
  end

  { "first read" => nil, "read with no due alarms" => ALARM - 1.day }.each do |read, watermark|
    test "a #{read} advances the watermark without expiring the pending setup approval" do
      card = travel_to(ALARM - 1.minute) do
        @agent.update!(alarms_read_until: watermark)
        open_setup_card
      end
      version = card.approval_version
      travel_to(ALARM + 30.seconds) do
        sweep
        assert_equal Time.current, @agent.reload.alarms_read_until
        assert_empty mails
        assert_no_difference -> { @agent.revisions.count } do
          card.reload.approve!(by: @agent.workspace.owner, version: version)
        end
        perform_enqueued_jobs(only: ToolEnableJob)
        assert card.reload.succeeded?
        assert_empty Approval::ToolEnable::TOOLS - @agent.reload.tool_names
      end
    end
  end

  test "mail advances the watermark through the last successful send without expiring an instruction approval" do
    caldav_put("tasks", "stretch", task_ics(summary: "Stretch", extra: "RRULE:FREQ=MINUTELY;INTERVAL=5;COUNT=3"))
    card = travel_to(ALARM - 1.minute) { open_instruction_card }
    version = card.approval_version

    travel_to(ALARM + 5.minutes + 30.seconds) do
      with_mail_server_taking(1) { sweep }
      assert_equal "Reminder: Stretch", mails.sole.subject
      assert_equal ALARM, @agent.reload.alarms_read_until, "a failed later send must skip the final write"
      card.reload.approve!(by: @agent.user, version: version)
      assert_equal "saved", receive_instruction_change.fetch(:result).fetch("instructions")
      assert_equal "Keep the notes brief.", @agent.reload.instructions
    end
  end

  test "an actual edit still invalidates both kinds of pending approval" do
    setup_card, instruction_card = travel_to(ALARM - 1.minute) { [ open_setup_card, open_instruction_card ] }
    versions = [ setup_card, instruction_card ].map(&:approval_version)
    agent_version = @agent.reload.updated_at

    travel_to(ALARM + 30.seconds) do
      sweep
      assert_equal agent_version, @agent.reload.updated_at
      @agent.update!(instructions: "Write a full account.")
      assert_raises(Invocation::StaleApproval) { setup_card.reload.approve!(by: @agent.workspace.owner, version: versions.first) }
      assert_raises(Invocation::StaleApproval) { instruction_card.reload.approve!(by: @agent.user, version: versions.last) }
      assert_nil setup_card.reload.approval
      assert_nil instruction_card.reload.approval
    end
  end

  test "a missing agent at the watermark write fails visibly" do
    @agent.update!(alarms_read_until: nil)
    stale = Agent.find(@agent.id)
    @agent.destroy!

    assert_raises(ActiveRecord::RecordNotSaved) { AlarmMailerJob.perform_now(stale) }
  end

  # Each minute's try can keep a provider's block up: a server that refuses us is asked once an hour, for every agent together.
  test "while the mail server blocks us one alarm is tried an hour, whichever agent's, and each goes once it takes mail again" do
    with_three_agents_due do |server|
      server.mode = :greeting
      every_minute(for: 3.hours)
      assert_includes 3..4, server.calls.size, "the first at once, then hourly: #{server.calls}"
      assert_operator server.calls.each_cons(2).map { |one, two| two - one }.min, :>=, 59.minutes
      assert_empty server.taken

      server.mode = :takes
      every_minute(for: 61.minutes)
      assert_equal 3, server.taken.size
      assert_equal 3, server.taken.uniq(&:first).size
    end
  end

  test "a mail server away for a few minutes is still tried each minute, and hourly only once that has lasted" do
    with_three_agents_due do |server|
      server.mode = :hangs_up
      every_minute(for: 3.minutes)
      server.mode = :takes
      every_minute(for: 1.minute)
      assert_equal 3, server.taken.size, "a restart holds nothing up"
    end

    with_three_agents_due do |server|
      server.mode = :hangs_up
      every_minute(for: 3.hours)
      assert_operator server.calls.count { it > server.calls.first + 10.minutes }, :<=, 3, "hourly from then on: #{server.calls}"
    end
  end

  # The reminder that met the first was deleted, so no send ever said the server was well again.
  test "a short failure days after another is not taken for a long one" do
    with_three_agents_due do |server|
      server.mode = :hangs_up
      every_minute(for: 1.minute)
      @caldav_items["tasks"].delete("plumber")
      server.mode = :takes
      travel 2.days
      every_minute(for: 1.minute)

      caldav_put("tasks", "bins", task_ics(summary: "Put the bins out", due: (Time.current + 16.minutes).utc.strftime("%Y%m%dT%H%M%SZ")))
      server.mode = :hangs_up
      every_minute(for: 2.minutes)
      server.mode = :takes
      every_minute(for: 1.minute)
      assert_equal 3, server.taken.size
    end
  end

  # "Excessive rejected recipients" is one reason a provider gives for a block: an address it refuses for good is
  # asked once an hour, and only that agent's alarms wait.
  test "an agent whose own address is refused is tried once an hour, and other agents' alarms go on time" do
    with_three_agents_due do |server|
      server.dead_address = "#{@agent.email_name}@agents.example"
      every_minute(for: 20.minutes)
      assert_equal 2, server.taken.size
      assert_equal 3, server.calls.size, "the refused one tried once"

      caldav_put("tasks", "bins", task_ics(summary: "Put the bins out", due: (Time.current + 16.minutes).utc.strftime("%Y%m%dT%H%M%SZ")))
      every_minute(for: 2.minutes)
      assert_equal 4, server.taken.size, "at once"
      every_minute(for: 38.minutes)
      assert_equal 5, server.calls.size, "and not again within the hour"
    end
  end

  test "an address that works again gets its waiting alarms at the hour's try, and the next on time" do
    with_three_agents_due do |server|
      server.dead_address = "#{@agent.email_name}@agents.example"
      every_minute(for: 30.minutes)
      server.dead_address = nil
      every_minute(for: 10.minutes)
      assert_equal 2, server.taken.size, "not before its hour"
      every_minute(for: 22.minutes)
      assert_equal 3, server.taken.size

      caldav_put("tasks", "bins", task_ics(summary: "Put the bins out", due: (Time.current + 16.minutes).utc.strftime("%Y%m%dT%H%M%SZ")))
      every_minute(for: 2.minutes)
      assert_equal 6, server.taken.size, "the limit is gone"
    end
  end

  # The first agent tried after a block is the one whose address is dead.
  test "after a refusal ends, one agent's dead address holds up no other agent's alarms" do
    with_three_agents_due do |server|
      first = Agent.with_own_calendar.order(:id).first
      server.mode = :greeting
      every_minute(for: 5.minutes)
      assert_empty server.taken

      server.mode = :takes
      server.dead_address = "#{first.email_name}@agents.example"
      every_minute(for: 61.minutes)
      assert_equal 2, server.taken.size
    end
  end

  test "a sustained calendar failure past PollingOutage::FOR reports once" do
    cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    @agent.update!(caldav_password: "wrong-password")

    travel_to(ALARM + 30.seconds) do
      assert_no_error_reported { AlarmMailerJob.perform_now(@agent) }
    end

    travel_to(ALARM + 30.seconds + PollingOutage::FOR) do
      assert_error_reported(DurableAssistants::Caldav::Error) { AlarmMailerJob.perform_now(@agent.reload) }
      assert_no_error_reported { AlarmMailerJob.perform_now(@agent.reload) }
    end
  ensure
    Rails.cache = cache if cache
  end

  test "a per-list read failure is reported to Rails.error while holding only that list" do
    caldav_put("calendar", "standup", event_ics(summary: "Standup", start: ":20261119T193000Z", finish: ":20261119T200000Z"))
    caldav_put("tasks", "plumber", task_ics(summary: "Call the plumber"))
    stub_request(:report, "#{CaldavTestHelper::URL}/agent-1/calendar/").to_raise(Net::ReadTimeout)

    reported = capture_errors do
      travel_to(ALARM + 30.seconds) { sweep }
    end

    assert_equal [ "Reminder: Call the plumber" ], mails.map(&:subject)
    assert_equal 1, reported.size
    entry = reported.sole
    assert_kind_of DurableAssistants::Caldav::Error, entry[:error]
    assert_equal true, entry[:handled]
    assert_equal :error, entry[:severity]
    assert_equal({ agent_id: @agent.id, list: "calendar" }, entry[:context].slice(:agent_id, :list))
  end

  private
    def capture_errors
      reported = []
      subscriber = Struct.new(:events) do
        def report(error, handled:, severity:, context:, source: nil)
          events << { error: error, handled: handled, severity: severity, context: context }
        end
      end.new(reported)
      Rails.error.subscribe(subscriber)
      yield
      reported
    ensure
      Rails.error.unsubscribe(subscriber) if subscriber
    end
    OWN_SERVER = "https://dav.mail.example.com".freeze
    OWN_HOME = "/dav/calendars/desk/".freeze
    READ_ONLY_HOME = "/dav/calendars/old/".freeze

    def sweep = with_mail { perform_enqueued_jobs(only: AlarmMailerJob) { AlarmSweepJob.perform_now } }

    def mails = ActionMailer::Base.deliveries

    def open_setup_card
      Approval::ToolEnable.open!(workspace: @agent.workspace, agent_id: @agent.id, owner: @agent.workspace.owner, request_id: SecureRandom.uuid)
    end

    def open_instruction_card
      assert_equal "waiting", receive_instruction_change.fetch(:status)
      @conversation.invocations.find_by!(tool_name: "change_yourself")
    end

    def receive_instruction_change
      conversation = @conversation.reload
      input = { task_id: "instructions", call_id: "change", tool: "change_yourself", arguments: { "instructions" => "Keep the notes brief." } }
      Invocation.receive(conversation, **input, digest: Invocation.digest_for(conversation, **input))
    end

    # Two more agents beside hers, each with an alarm due now on the one calendar server.
    def with_three_agents_due
      cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new # the test's own is a null store, which keeps nothing
      travel_to ALARM
      caldav_put("tasks", "plumber", task_ics(summary: "Call the plumber"))
      %w[ Bea Cal ].each { create_user(name: it).tap(&:reload).agents.sole.update!(caldav_username: "agent-1", caldav_password: "app-password") }
      Agent.with_own_calendar.update_all(alarms_read_until: ALARM - 1.minute)
      server = FakeMailServer.new
      AlarmMailer.delivery_method, AlarmMailer.smtp_settings = :smtp, server.settings
      yield server
    ensure
      AlarmMailer.delivery_method, AlarmMailer.smtp_settings = :test, ActionMailer::Base.smtp_settings
      server.stop
      travel_back
      Rails.cache = cache
    end

    def every_minute(**lasting)
      (lasting.fetch(:for) / 1.minute).to_i.times do
        travel 1.minute
        sweep
      end
    end

    # A mail server that takes `count` messages, then refuses the rest, as one
    # going down in the middle of a run.
    class MailServer < Struct.new(:settings)
      def deliver!(mail) = settings[:taken].shift ? ActionMailer::Base.deliveries << mail : raise(Net::SMTPServerBusy, "busy")
    end
    ActionMailer::Base.add_delivery_method :failing_midway, MailServer

    def with_mail_server_taking(count)
      AlarmMailer.delivery_method, AlarmMailer.failing_midway_settings = :failing_midway, { taken: [ true ] * count }
      yield
    ensure
      AlarmMailer.delivery_method = :test
    end

    # A mail server that refuses the connection: nothing listens on the port.
    def with_smtp_down
      AlarmMailer.delivery_method, AlarmMailer.smtp_settings = :smtp, { address: "127.0.0.1", port: 9 }
      yield
    ensure
      AlarmMailer.delivery_method, AlarmMailer.smtp_settings = :test, ActionMailer::Base.smtp_settings
    end

    def with_mail(&block)
      with_setting(:mail, :domain, "agents.example") do
        with_setting(:mail, :smtp_address, "smtp.agents.example", &block)
      end
    end

    # A task as a phone or calendar_save_task writes one: a reminder fifteen
    # minutes before it is due.
    def task_ics(summary:, notes: nil, due: DUE, start: nil, status: "NEEDS-ACTION", trigger: "TRIGGER;RELATED=END:-PT15M", attendees: [], extra: nil)
      calendar(<<~ICS)
        BEGIN:VTODO
        UID:#{summary.parameterize}@durable-assistants
        SUMMARY:#{summary}
        #{"DESCRIPTION:#{notes}\n" if notes}#{"DUE:#{due}\n" if due}#{"DTSTART:#{start}\n" if start}#{"#{attendees.join("\n")}\n" if attendees.any?}#{"#{extra}\n" if extra}#{"STATUS:#{status}\n" if status}#{alarm(summary, trigger) if trigger}
        END:VTODO
      ICS
    end

    # An event as a phone stores it, with any occurrence moved to another
    # time beside it under the same UID, as RFC 5545 keeps an override.
    def event_ics(summary:, start:, finish:, trigger: "TRIGGER:-PT15M", extra: nil, moved: {})
      overrides = moved.map do |from, to|
        "BEGIN:VEVENT\nUID:#{summary.parameterize}\nRECURRENCE-ID:#{from}\nDTSTART:#{to}\nSUMMARY:#{summary}\n#{alarm(summary, trigger)}\nEND:VEVENT"
      end
      calendar(<<~ICS)
        BEGIN:VEVENT
        UID:#{summary.parameterize}
        SUMMARY:#{summary}
        DTSTART#{start}
        DTEND#{finish}
        #{"#{extra}\n" if extra}#{alarm(summary, trigger)}
        END:VEVENT
        #{overrides.join("\n")}
      ICS
    end

    def alarm(summary, trigger) = "BEGIN:VALARM\nACTION:DISPLAY\nDESCRIPTION:#{summary}\n#{trigger}\nEND:VALARM"

    # "No alarm", as a phone keeps it (RFC 9074).
    def never_alarm(trigger) = "BEGIN:VALARM\nACTION:NONE\n#{trigger}\nEND:VALARM"

    def calendar(components) = "BEGIN:VCALENDAR\nVERSION:2.0\nPRODID:-//durable-assistants//EN\n#{components.gsub(/^\n/, "")}END:VCALENDAR\n"

    # A reminder that fires on arriving somewhere, as iOS Reminders stores it
    # (Tool::Calendar::Place): its trigger is Reminders' own time, long past.
    def place_task_ics
      task_ics(summary: "Buy milk", trigger: "TRIGGER;VALUE=DATE-TIME:#{Tool::Calendar::Place::TRIGGER}\nUID:place-alarm\n" \
        "X-APPLE-PROXIMITY:ARRIVE\nX-APPLE-STRUCTURED-LOCATION;VALUE=URI;X-TITLE=The shop:geo:43.6,-79.3")
    end

    # The agent's own calendar server: a home it owns with one task list, and
    # beside it a colleague's home it only reads, each holding a due alarm.
    def own_server
      items = { OWN_HOME => task_ics(summary: "Order the paper"), READ_ONLY_HOME => task_ics(summary: "Their own errand") }
      stub_request(:any, /\A#{Regexp.escape(OWN_SERVER)}/).to_return do |request|
        home = items.keys.find { request.uri.path.start_with?(it) }
        case request.method
        when :propfind
          multistatus([ collection(home, "Desk", nil, owner: home), collection("#{home}todo/", "Desk to do", "VTODO", owner: home) ])
        when :report then multistatus([ item("#{home}todo/one.ics", %("e1"), items.fetch(home)) ])
        end
      end
    end
end
