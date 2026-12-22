require "test_helper"
require "action_mailbox/test_helper"
require_relative "../test_helpers/text_journey_helper"
require_relative "../test_helpers/email_test_helper"

# Journey 1 by mail: the owner emails her agent through the inbound mail path
# (ActionMailbox, ReceivedMail), and is always answered by email, never
# silence: a run that ends in words mails them back (Conversation::AnswerBack);
# one that fails mails what went wrong.
class AlwaysAnsweredByEmailJourneyTest < ActionDispatch::IntegrationTest
  include TextJourneyHelper, EmailTestHelper, ActionMailbox::TestHelper

  setup do
    start_journey
    install_email_settings
    Rails.application.config.x.mail.merge!(
      domain: "agents.example.test",
      smtp_address: "smtp.agents.example.test",
      imap_address: "imap.agents.example.test"
    )
    Agent.where(id: @agent.id).update_all(email_name: "assistant")
    @agent.reload
    ActionMailer::Base.deliveries.clear
  end
  teardown do
    remove_email_settings
    end_journey
  end

  test "an email is answered by email, and a run that fails is answered with what went wrong, never silence" do
    asked = owner_emails("Thursday?", "What's on Thursday?", "j1-a@example.test")
    assert_includes thread_words.last, "What's on Thursday?", "her email reached her agent"

    run_ends(asked, "Dentist at noon.", request_id: asked)
    assert_equal 1, mails_to_owner.size
    reply = mails_to_owner.sole
    assert_equal "Re: Thursday?", reply.subject
    assert_equal "j1-a@example.test", reply.in_reply_to
    assert_equal "auto-replied", reply.header["Auto-Submitted"]&.value
    assert_equal "Dentist at noon.", first_line(reply)

    # Without a custom support address: plain couldn't-finish email in the same thread.
    asked = owner_emails("Friday?", "And Friday?", "j1-b@example.test")
    run_ends(asked, failure: "model_request_failed", request_id: asked)
    assert_equal 2, mails_to_owner.size, "the failed run is answered by email too"
    failed = mails_to_owner.last
    assert_equal "Re: Friday?", failed.subject
    assert_equal "j1-b@example.test", failed.in_reply_to
    assert_equal "I hit a problem and couldn't finish that. Please send it again.", first_line(failed)

    # An install with a support address of its own: the failed-run email says where to write.
    with_setting(:app, :support_address, "help@example.test") do
      asked = owner_emails("Saturday?", "And Saturday?", "j1-c@example.test")
      run_ends(asked, failure: "model_request_failed", request_id: asked)
    end
    assert_equal 3, mails_to_owner.size
    assert_equal "I hit a problem and couldn't finish that. Please send it again, and if it still fails, write to help@example.test.", first_line(mails_to_owner.last)
  end

  private
    def owner_emails(subject, body, message_id)
      receive_inbound_email_from_mail(from: "Owner <#{@owner.email}>", to: @agent.email_address, subject: subject, body: body, message_id: message_id)
      settle_jobs
      "email:#{@agent.id}:#{message_id}"
    end

    def mails_to_owner = ActionMailer::Base.deliveries.select { it.to == [ @owner.email ] }
    def first_line(mail) = mail.text_part&.decoded.to_s.strip.lines.first.to_s.strip
end
