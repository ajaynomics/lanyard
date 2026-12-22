require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class ConversationsHelperTest < ActionView::TestCase
  include AgentTestHelper

  # A fresh owner's walk (16 Dec): a row read "[Text you sent to 6045550199. Sent …]", and then the masked code.
  test "a row shows a text the app sent by its words alone, and never the masked code text" do
    agent = create_user(name: "Sam").agents.sole
    conversation = create_conversation(agent)
    note = "[Text you sent to 6045550199. Sent 2026-12-14 09:00 PST (17:00Z).]\n\n"
    conversation.messages.create!(entry_key: "1", entry_id: 1, role: "user", request_id: "sent-text:setting-up:#{conversation.id}",
      sender: agent.name, content: "#{note}#{Conversation::SETTING_UP}")
    listed = -> { agent.workspace.conversations.with_preview.find(conversation.id) }
    assert_equal Conversation::SETTING_UP, message_preview(listed.())

    conversation.messages.create!(entry_key: "2", entry_id: 2, role: "user", request_id: "sent-text:approval-code:1:job-1",
      sender: agent.name, content: "#{note}A confirmation code, its digits masked: Your code is ••••••. Don't share it.")
    assert_equal Conversation::SETTING_UP, message_preview(listed.()), "the row keeps the words before it"
  end
  test "a row's time is short: now, minutes, hours today, the weekday this week, then the date" do
    now = Time.zone.local(2026, 11, 12, 15, 0)
    assert_equal "now", list_time(now - 20.seconds, now: now)
    assert_equal "now", list_time(now + 5.seconds, now: now), "a clock a little ahead"
    assert_equal "4m", list_time(now - 4.minutes, now: now)
    assert_equal "59m", list_time(now - 59.minutes, now: now)
    assert_equal "2h", list_time(now - 2.hours - 10.minutes, now: now)
    assert_equal "14h", list_time(now - 14.hours, now: now)
    assert_equal "Wed", list_time(now - 1.day, now: now)
    assert_equal "Mon", list_time(Time.zone.local(2026, 11, 9, 9), now: now)
    assert_equal "Nov 5", list_time(Time.zone.local(2026, 11, 5, 9), now: now)
    assert_equal "12/30/25", list_time(Time.zone.local(2025, 12, 30, 9), now: now)
  end

  test "just after midnight, two hours ago is yesterday's weekday, not hours" do
    now = Time.zone.local(2026, 11, 12, 1, 0)
    assert_equal "Wed", list_time(now - 2.hours, now: now)
  end
end
