require "test_helper"

class AgentMailerTest < ActiveSupport::TestCase
  test "say_method raises when an invitation has no text/calendar part" do
    message = Mail.new do
      body "plain only"
    end

    assert_raises(RuntimeError) { AgentMailer.new.send(:say_method, message, "REQUEST") }
  end

  test "say_method writes method onto the text/calendar part" do
    message = Mail.new do
      text_part do
        body "plain invitation"
      end
      part content_type: "text/calendar; charset=UTF-8", body: "BEGIN:VCALENDAR\r\nEND:VCALENDAR\r\n"
    end

    AgentMailer.new.send(:say_method, message, "REQUEST")

    part = message.all_parts.find { it.mime_type == "text/calendar" }
    assert_equal "text/calendar; charset=UTF-8; method=REQUEST", part.content_type
  end
end
