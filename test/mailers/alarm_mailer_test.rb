require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"

class AlarmMailerTest < ActionMailer::TestCase
  include AgentTestHelper
  include EmailTestHelper

  setup do
    install_email_settings
    @user = create_user(name: "Maya", email: "maya@example.test")
    @agent = @user.agents.sole
  end

  teardown { remove_email_settings }

  test "from is no-reply at the mail domain, and nil with no domain" do
    assert_equal "no-reply@agents.example", AlarmMailer.from
    with_setting(:mail, :domain, nil) { assert_nil AlarmMailer.from }
  end

  test "address_of and due mail the agent's primary mail account when mail_primary? is on, and its app address otherwise" do
    assert_equal @agent.email_address, AlarmMailer.address_of(@agent)

    @agent.create_mail_account!(address: "desk@mail.example.test", smtp_host: "smtp.mail.example.test",
      vault_entry: "Agent mailbox", primary: true)
    @agent.reload
    assert_predicate @agent, :mail_primary?
    assert_equal "desk@mail.example.test", AlarmMailer.address_of(@agent)

    due_at = Time.utc(2026, 12, 14, 15, 0)
    todo = Icalendar::Todo.new
    todo.summary = "Pay invoice"
    todo.due = Icalendar::Values::DateTime.new(due_at, "tzid" => "UTC")
    alarm = Agent::Alarm.new(@agent, list: "Tasks", id: "t-1", item: todo, alarm: nil, occurrence: due_at, at: due_at)

    mail = AlarmMailer.due(@agent, alarm).deliver_now
    assert_equal [ "desk@mail.example.test" ], mail.to
    assert_equal [ "no-reply@agents.example" ], mail.from
    assert_equal "Reminder: Pay invoice", mail.subject
    assert_equal "alarm.#{alarm.key}@agents.example", mail.message_id
    assert_equal @agent, Agent.find_by_token_for(:own_alarm, mail[AlarmMailer::HEADER].to_s)
    assert_nil mail[Agent::OwnersReminder::HEADER]
  end
end
