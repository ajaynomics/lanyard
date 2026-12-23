require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/caldav_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/fake_mail_server"

# A mail server may refuse everything an install sends for days, and mail tried once then would be lost. Mail
# we know didn't go is held and tried again for three days; mail that may have gone never is.
class RefusedMailTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include AgentTestHelper, CaldavTestHelper, EmailTestHelper

  START = Time.utc(2026, 11, 19, 12)
  # Each by name: another test may have set one's own way out, which outlives ApplicationMailer's.
  MAILERS = [ AgentMailer, AlarmMailer, WorkspaceMailer ].freeze
  # Refused before any message was handed over, or refused it with "later".
  NOT_SENT = [ *%i[ greeting busy_greeting sign_in hangs_up no_greeting deferred deferred_message ], *FakeMailServer::STOPS.keys ].freeze

  setup do
    @cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new # the test's own is a null store, which keeps nothing
    install_sidecar_settings
    install_email_settings
    install_caldav
    @server = FakeMailServer.new
    @ways_out = MAILERS.index_with { [ it.delivery_method, it.smtp_settings ] }
    MAILERS.each { send_by it, :smtp, @server.settings }
    Rails.application.config.x.mail[:smtp_address] = "127.0.0.1"
    travel_to START
    @alice = create_user(name: "Alice")
    @agent = @alice.agents.sole
    @conversation = create_conversation(@agent)
    @shop = Workspace.create!(name: "Shop").tap { it.memberships.create!(user: @alice, role: "owner") }
    clear_enqueued_jobs
  end

  teardown do
    @ways_out.each { |mailer, way| send_by mailer, *way }
    @server.stop
    remove_caldav
    remove_email_settings
    remove_sidecar_settings
    Rails.cache = @cache
  end

  NOT_SENT.each do |mode|
    test "mail refused with #{mode} is held and goes once when the server takes mail again" do
      @server.mode = mode
      invite "guest"
      run_mail for: 5.hours
      assert_empty @server.taken
      assert_equal 1, queued.size, "still held"

      @server.mode = :takes
      run_mail for: 3.hours
      assert_equal 1, @server.taken.size
      assert_empty queued
    end
  end

  test "a server that can't be reached is tried five times in minutes, as before, then held" do
    with_no_route do |tries|
      invite "guest"
      run_mail for: 10.minutes
      assert_equal 5, tries.size
      run_mail for: 5.hours
      assert_includes 9..11, tries.size, "then once an hour"
    end
    run_mail for: 2.hours
    assert_equal 1, @server.taken.size
  end

  test "an address the server refuses for good is never tried again" do
    @server.mode = :refused_address
    invite "gone"
    assert_raises(Net::SMTPFatalError) { run_mail for: 4.days }
    assert_equal 1, @server.calls.size
    assert_empty queued
  end

  FakeMailServer::TOOK_IT.each do |mode|
    test "mail the server may have taken (#{mode}) is handed over once, and never again" do
      @server.mode = mode
      invite "guest"
      begin
        run_mail for: 4.days
      rescue Net::ReadTimeout, EOFError
        nil # it failed, and stays failed
      end
      assert_equal 1, @server.taken.size
      assert_empty queued
    end
  end

  test "held mail is given up after three days" do
    @server.mode = :greeting
    invite "guest"
    run_mail for: 71.hours
    assert_equal 1, queued.size
    assert_raises(Net::SMTPFatalError) { run_mail for: 3.hours }
    assert_empty queued
  end

  test "a server that restarts for a minute holds up no one's mail for an hour" do
    @server.mode = :hangs_up
    3.times { invite "early#{it}" }
    run_mail for: 10.seconds
    @server.mode = :takes
    invite "guest"
    run_mail for: 1.second
    assert_equal 1, @server.taken.size, "new mail goes at once"
    run_mail for: 10.minutes
    assert_equal 4, @server.taken.size, "and what met the restart, minutes later"
  end

  test "MXroute's block, a 554 as we connect, is met once and then tried hourly" do
    @server.mode = :greeting
    3.times { invite "guest#{it}" }
    run_mail for: 59.minutes
    assert_equal 1, @server.calls.size
  end

  # One agent's own mailbox and the install's may be on the same server.
  test "one mailbox's wrong password holds up that mailbox alone" do
    send_by WorkspaceMailer, :smtp, @server.settings.merge(user_name: "wrong@agents.example")
    @server.wrong_password_of = "wrong@agents.example"
    2.times { invite "guest#{it}" }
    run_mail for: 1.minute
    calls = @server.calls.size
    assert_equal 1, calls, "its own mail is tried once an hour"

    card "open"
    run_mail for: 1.minute
    assert_equal 1, @server.taken.size, "another mailbox's goes at once"
    @server.wrong_password_of = nil
    run_mail for: 2.hours
    assert_equal 3, @server.taken.size, "and its own once the password is right"
  end

  test "one address put off by the server holds up no other mail" do
    @server.mode = :deferred
    invite "slow"
    run_mail for: 1.minute
    @server.mode = :takes
    invite "guest"
    run_mail for: 1.minute
    assert_equal 1, @server.taken.size
  end

  # For mail of every kind.
  test "after a refusal ends, an address refused for good is no reason to keep the rest waiting" do
    @server.mode = :greeting
    3.times { invite "guest#{it}" }
    run_mail for: 5.minutes
    @server.mode, @server.dead_address = :takes, "guest0@example.net"
    assert_raises(Net::SMTPFatalError) { run_mail for: 70.minutes }
    run_mail for: 5.minutes
    assert_equal 2, @server.taken.size
  end

  test "a held mail's slow pace is its own: the next mail on that thread goes at once" do
    @server.mode = :greeting
    invite "guest"
    run_mail for: 1.minute
    @server.mode = :takes
    run_mail for: 1.hour
    assert_equal 1, @server.taken.size
    assert_nil MailServer.held
    WorkspaceMailer.connect_link(@shop, "https://agents.example/connect/x", subject: "Connect Gmail").deliver_now
    assert_equal 2, @server.taken.size
  end

  # A block, whole: two days refused with mail and alarms coming in, then the server takes mail again.
  test "after two days refused, a full queue goes out once each, nothing out of date, slowly" do
    caldav_put("tasks", "bins", bins_due(START + 5.hours))
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password", alarms_read_until: START)
    @server.mode = :greeting
    40.times { invite "guest#{it}" }
    link = "https://agents.example/connect/x"
    WorkspaceMailer.connect_link(@shop, link, subject: "Connect Gmail", expires_at: 30.minutes.from_now).deliver_later
    open_card, settled, lapsed = %w[ open settled lapsed ].map { card(it) }
    settled.update!(state: "denied")
    lapsed.update!(expires_at: 1.hour.from_now)
    open_card.update!(expires_at: 4.days.from_now)
    run_mail for: 47.hours, alarms: true

    per_hour = @server.calls.group_by { (it - START).to_i / 3600 }.transform_values(&:size)
    assert_operator per_hour.values.max, :<=, 1, "one attempt an hour, alarms included: #{per_hour}"
    assert_operator @server.calls.size, :>=, 40, "and it does keep trying"
    assert_empty @server.taken

    @server.mode = :takes
    run_mail for: 6.hours, alarms: true

    ids = @server.taken.map(&:first)
    assert_equal ids.uniq.size, ids.size, "no duplicates"
    assert_equal 40 + 1 + 1, ids.size, "every invitation, the card still open and the alarm; no link or card that is over"
    assert_equal 1, ids.count { it.start_with?("alarm") }
    assert_empty queued
    gaps = @server.taken.map(&:last).each_cons(2).map { |earlier, later| later - earlier }
    assert_operator gaps.min(gaps.size - 1).min, :>=, MailServer::PACE - 1, "no burst"
  end

  test "an assistant's own email while the server refuses says nothing was sent, without calling on it again" do
    @server.mode = :greeting
    first, second = %w[ a b ].map { send_email(it) }

    assert_equal 1, @server.calls.size
    [ first, second ].each do |call|
      assert_match(/nothing was sent/, call.error)
      assert_equal "not_sent", call.dispatch.state
    end
  end

  test "an alarm the server may have taken is not mailed again" do
    caldav_put("tasks", "bins", bins_due(Time.current + 1.minute))
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password", alarms_read_until: Time.current)
    @server.mode = :no_answer
    run_mail for: 3.hours, alarms: true
    assert_equal 1, @server.calls.size
  end

  # The setup reminder's Gmail link opens for three days, and the export's file is kept for one.
  test "a setup reminder and an export notice held past what they point to are not sent" do
    @shop.export.attach(io: StringIO.new("zip"), filename: "export.zip")
    @server.mode = :greeting
    WorkspaceMailer.export_ready(@shop).deliver_later
    WorkspaceMailer.onboarding_nudge(@shop, subject: "Your setup", body: "https://agents.example/gmail/x", expires_at: 1.day.from_now).deliver_later
    run_mail for: 25.hours
    @server.mode = :takes
    run_mail for: 3.hours
    assert_empty @server.taken
    assert_empty queued
  end

  FakeMailServer::STOPS.each_key do |mode|
    test "a reminder the server was never given (#{mode}) goes once it takes mail again" do
      caldav_put("tasks", "bins", bins_due(Time.current + 1.minute))
      @agent.update!(caldav_username: "agent-1", caldav_password: "app-password", alarms_read_until: Time.current)
      @server.mode = mode
      run_mail for: 5.minutes, alarms: true
      @server.mode = :takes
      run_mail for: 5.minutes, alarms: true
      assert_equal 1, @server.taken.size
    end
  end

  # Held mail fails no job, so the failed-jobs alert says nothing.
  test "a server that starts refusing us is reported once, alarms and all, and again only after it recovers" do
    caldav_put("tasks", "bins", bins_due(START + 1.minute))
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password", alarms_read_until: START)
    %i[ greeting sign_in greeting ].each do |mode|
      @server.mode = mode
      reports = capture_error_reports { 3.times { invite "guest#{it}-#{Time.current.to_i}" } and run_mail for: 24.hours, alarms: true }
      assert_equal 1, reports.size, "#{mode}: #{reports.map { it.error.class }}"
      assert_match(/\A127\.0\.0\.1\b/, reports.sole.context[:mail_server])
      assert_no_match(/box@/, reports.sole.context.inspect, "no one's address")
      @server.mode = :takes
      assert_empty capture_error_reports { run_mail for: 3.hours, alarms: true }
    end
  end

  test "with the cache down, held mail waits its hour" do
    Rails.cache = ActiveSupport::Cache::NullStore.new
    @server.mode = :greeting
    invite "guest"
    run_mail for: 59.minutes
    assert_equal 1, @server.calls.size
    assert_equal 1, queued.size
  end

  # The queue itself stood still a while, so every held mail's place has come at once.
  test "ten held emails go one a minute once the server takes mail again, and a new one goes straight away" do
    @server.mode = :greeting
    10.times { invite "guest#{it}" }
    run_mail for: 5.hours
    @server.mode = :takes
    travel 2.hours
    run_mail for: 90.seconds
    held = @server.taken.size
    assert_equal 2, held
    invite "new"
    run_mail for: 1.second
    assert_equal held + 1, @server.taken.size, "straight away"
    new = @server.taken.last

    run_mail for: 20.minutes
    assert_equal 11, @server.taken.size
    gaps = (@server.taken - [ new ]).map(&:last).each_cons(2).map { |earlier, later| later - earlier }
    assert_operator gaps.min, :>=, MailServer::PACE - 1
  end

  test "a long backlog keeps to one a minute past its first hour, though the queue stands still again" do
    @server.mode = :greeting
    80.times { invite "guest#{it}" }
    run_mail for: 5.hours
    @server.mode = :takes
    travel 2.hours
    run_mail for: 65.minutes
    travel 30.minutes
    run_mail for: 2.hours
    assert_equal 80, @server.taken.size
    gaps = @server.taken.map(&:last).each_cons(2).map { |earlier, later| later - earlier }
    assert_operator gaps.min, :>=, MailServer::PACE - 1
  end

  test "several agents' reminders go one a minute just after a block" do
    caldav_put("tasks", "bins", bins_due(START + 1.minute))
    2.times { create_user(name: "Bea #{it}") }
    Agent.update_all(caldav_username: "agent-1", alarms_read_until: START)
    Agent.find_each { it.update!(caldav_password: "app-password") }
    @server.mode = :greeting
    run_mail for: 30.minutes, alarms: true
    @server.mode = :takes
    run_mail for: 90.minutes, alarms: true

    assert_equal Agent.with_own_calendar.count, @server.taken.size
    gaps = @server.taken.map(&:last).each_cons(2).map { |earlier, later| later - earlier }
    assert_operator gaps.min, :>=, MailServer::PACE - 1
  end

  # The proof that a reminder is her own lasts two days (Agent, :own_alarm). An alarm is written afresh at each try, never
  # held as written, so one that waited three still reads as hers.
  test "a reminder that came due three days before the server takes mail again still proves it is the agent's own" do
    caldav_put("tasks", "bins", bins_due(START + 1.hour))
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password", alarms_read_until: START)
    @server.mode = :greeting
    run_mail for: 73.hours, alarms: true
    assert_empty @server.taken
    @server.mode = :takes
    run_mail for: 2.hours, alarms: true

    reminder = Mail.new(@server.messages.sole)
    assert_match "it was due 2026-11-19", reminder.body.to_s
    assert ReceivedMail.new(reminder, message_id: reminder.message_id).send(:own_alarm?, @agent)
    travel 2.days + 1.minute
    assert_not ReceivedMail.new(reminder, message_id: reminder.message_id).send(:own_alarm?, @agent), "the proof itself lasts as long as before"
  end

  # Production keeps this in the cache database (config/cache.yml), where two workers may ask at once.
  test "whose turn it is and each held mail's place hold on Solid Cache" do
    make_cache_table unless SolidCache::Entry.table_exists?
    Rails.cache = ActiveSupport::Cache.lookup_store(:solid_cache_store)
    @server.mode = :greeting
    3.times { invite "guest#{it}" }
    run_mail for: 5.hours
    assert_includes 5..6, @server.calls.size, "one attempt an hour"

    @server.mode = :takes
    run_mail for: 2.hours
    assert_equal 3, @server.taken.map(&:first).uniq.size
    assert_equal 3, @server.taken.size
  end

  private
    # As db/cache_schema.rb has it: the tests' one database has none.
    def make_cache_table
      SolidCache::Entry.connection.create_table(:solid_cache_entries) do |t|
        t.binary :key, limit: 1024, null: false
        t.binary :value, limit: 536_870_912, null: false
        t.datetime :created_at, null: false
        t.integer :key_hash, limit: 8, null: false, index: { unique: true }
        t.integer :byte_size, limit: 4, null: false
      end
      SolidCache::Entry.reset_column_information
    end

    def send_by(mailer, method, settings) = (mailer.delivery_method, mailer.smtp_settings = method, settings)

    def invite(name) = @shop.invite("#{name}@example.net", by: @alice, admin: true)

    def queued = enqueued_jobs.select { it[:job] <= ActionMailer::MailDeliveryJob }

    # Runs queued mail as its time comes, and with `alarms:` the minute's read of them, for this long.
    def run_mail(**options)
      alarms, finish = options[:alarms], Time.current + options.fetch(:for)
      loop do
        job = queued.min_by { it[:at] || 0 }
        due = job && [ Time.at(job[:at] || 0).utc, Time.current ].max
        minute = Time.current + 1.minute if alarms
        break if [ due, minute ].compact.min.then { it.nil? || it > finish }
        if minute && (due.nil? || minute < due)
          travel_to minute
          Agent.with_own_calendar.order(:id).each { AlarmMailerJob.perform_now(it) }
        else
          travel_to due
          queue_adapter.enqueued_jobs.delete(job)
          ActiveJob::Base.execute(job.select { |key, _| key.is_a?(String) })
        end
      end
      travel_to finish
    end

    def card(name)
      card = @conversation.invocations.create!(task_id: "7", call_id: name, tool_name: "send_email", arguments: {}, digest: name, state: "running")
      card.update_columns(state: "awaiting_person", expires_at: 1.day.from_now)
      scope = Push::Audience.for(@alice, @agent).scope
      AgentMailer.with(notice_scope: scope).needs_you(card, to: @alice.email).deliver_later
      card
    end

    def send_email(to)
      arguments = { "to" => [ "#{to}@example.net" ], "subject" => "Trip", "body" => "Booked." }
      payload = invocation_payload(@conversation, tool: "send_email", arguments: arguments, call_id: to)
      receive = -> { Invocation.receive(@conversation, task_id: 7, call_id: to, tool: "send_email", arguments: arguments, digest: payload[:digest]) }
      receive.call
      approve_if_waiting(@conversation, to)
      receive.call
      perform_enqueued_jobs(only: InvocationCallJob)
      @conversation.invocations.find_by!(call_id: to)
    end

    # No answer to a connection, as a firewall leaves it.
    def with_no_route
      tries, original = [], TCPSocket.method(:open)
      TCPSocket.define_singleton_method(:open) { |*| tries << Time.current and raise Errno::ETIMEDOUT }
      yield tries
    ensure
      TCPSocket.define_singleton_method(:open, original)
    end

    def bins_due(at) = "BEGIN:VCALENDAR\nVERSION:2.0\nPRODID:x\nBEGIN:VTODO\nUID:bins\nSUMMARY:Bins\nDUE:#{at.utc.strftime("%Y%m%dT%H%M%SZ")}\nEND:VTODO\nEND:VCALENDAR\n"
end
