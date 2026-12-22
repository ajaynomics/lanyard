require "test_helper"
require "socket"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"

# A "needs you" mail was lost when the SMTP server took too long to answer
# (Net::ReadTimeout, GlitchTip 2484): nothing tried it again. MailDeliveryJob
# now tries a timed-out mail again under the same Message-ID, its job's id, so a
# server that had accepted the first try still shows one mail; after the last try it raises.
class MailDeliveryJobTest < ActiveJob::TestCase
  include AgentTestHelper
  include EmailTestHelper

  # A mail server that answers too slowly the first `slow` times, then takes
  # the mail into Action Mailer's test deliveries. It opens no connection.
  class SlowServer
    cattr_accessor :slow, default: 0
    cattr_accessor :tried, default: []

    def initialize(settings) = @settings = settings

    def deliver!(mail)
      tried << mail.message_id
      raise Net::ReadTimeout, "the server took too long to answer" if (self.slow -= 1) >= 0
      ActionMailer::Base.deliveries << mail
    end
  end
  MAILERS = [ AgentMailer, WelcomeMailer ]
  ActionMailer::Base.add_delivery_method :slow_server, SlowServer unless ActionMailer::Base.delivery_methods.key?(:slow_server)

  setup do
    install_email_settings
    ActionMailer::Base.deliveries.clear
    SlowServer.tried = []
    # Each mailer's own: another test may have set one on AgentMailer itself.
    @delivery_methods = MAILERS.index_with(&:delivery_method)
    MAILERS.each { it.delivery_method = :slow_server }
    @opened = []
    opened, @open = @opened, TCPSocket.method(:open)
    TCPSocket.define_singleton_method(:open) { |host, *| opened << host; raise "a test opened a connection to #{host}" }
    @card = create_user.agents.sole.conversation.invocations.create!(task_id: "7", call_id: "notice", tool_name: "send_email", arguments: {}, digest: "d")
  end

  teardown do
    TCPSocket.define_singleton_method(:open, @open)
    @delivery_methods.each { |mailer, method| mailer.delivery_method = method }
    remove_email_settings
    assert_empty @opened, "nothing in a test reaches a mail server"
  end

  test "a read timeout is tried again later, under the same Message-ID, its job's" do
    SlowServer.slow = 1
    AgentMailer.needs_you(@card, to: "alice@example.test").deliver_later
    job_id = queued_mail.sole["job_id"]

    run_queued_mail
    assert_empty ActionMailer::Base.deliveries
    assert_operator queued_mail.sole["scheduled_at"].to_time, :>, Time.current, "tried again later, not at once"

    run_queued_mail
    assert_equal [ [ "alice@example.test" ] ], ActionMailer::Base.deliveries.map(&:to)
    assert_equal [ "#{job_id}@agents.example" ] * 2, SlowServer.tried, "the retry is the same mail"
    assert_empty queued_mail
  end

  test "any mailer's retry keeps its Message-ID: the welcome mail" do
    SlowServer.slow = 1
    person = create_user
    WelcomeMailer.welcome(person, person.agents.sole).deliver_later
    job_id = queued_mail.sole["job_id"]

    2.times { run_queued_mail }
    assert_equal [ "#{job_id}@agents.example" ] * 2, SlowServer.tried
    assert_equal [ [ person.email ] ], ActionMailer::Base.deliveries.map(&:to)
  end

  test "a mail sent at once, with no job, still gets a fresh Message-ID each time" do
    2.times { AgentMailer.needs_you(@card, to: "alice@example.test").deliver_now }
    assert_equal 2, SlowServer.tried.uniq.size
    assert SlowServer.tried.all? { it.end_with?("@agents.example") }, SlowServer.tried.inspect
  end

  test "after the fifth timeout it raises, and nothing more is sent or queued" do
    SlowServer.slow = 5
    AgentMailer.needs_you(@card, to: "alice@example.test").deliver_later

    4.times { run_queued_mail }
    assert_raises(Net::ReadTimeout) { run_queued_mail }
    assert_equal 5, SlowServer.tried.size
    assert_equal 1, SlowServer.tried.uniq.size
    assert_empty ActionMailer::Base.deliveries
    assert_empty queued_mail
  end

  test "a mail's own params still reach its mailer, and its job's id stays its Message-ID" do
    AgentMailer.with(notice_scope: [ 0, 0, 0, 0 ]).needs_you(@card, to: "alice@example.test").deliver_later
    run_queued_mail
    assert_empty SlowServer.tried, "a notice for no one in its scope is not sent"

    AgentMailer.with(delivery_job_id: "caller").needs_you(@card, to: "alice@example.test").deliver_later
    job_id = queued_mail.sole["job_id"]
    run_queued_mail
    assert_equal [ "#{job_id}@agents.example" ], SlowServer.tried
  end

  test "a test sends mail nowhere: its deliveries are Action Mailer's test list" do
    AgentMailer.delivery_method = @delivery_methods.fetch(AgentMailer)
    assert_equal :test, AgentMailer.delivery_method
    AgentMailer.needs_you(@card, to: "alice@example.test").deliver_later
    run_queued_mail
    assert_equal [ [ "alice@example.test" ] ], ActionMailer::Base.deliveries.map(&:to)
    assert_empty SlowServer.tried
  end

  private
    def queued_mail = enqueued_jobs.select { it["job_class"] == "MailDeliveryJob" }

    def run_queued_mail
      assert_equal 1, queued_mail.size, "after #{SlowServer.tried.size} tries, queued: #{enqueued_jobs.map { it["job_class"] }}"
      job = queued_mail.sole
      clear_enqueued_jobs
      ActiveJob::Base.execute(job)
    end
end
