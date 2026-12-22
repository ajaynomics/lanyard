require "test_helper"
require_relative "../test_helpers/text_journey_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/push_test_helper"

# 10DLC: an owner who left the texting box unticked gets no
# YES/NO text about a stranger's text. She hears of it by email and in the app.
class UntickedStrangerTextJourneyTest < ActionDispatch::IntegrationTest
  include TextJourneyHelper, EmailTestHelper, PushTestHelper

  STRANGER = "4165550177"

  setup do
    start_journey(texts_agreed: false)
    install_email_settings
    install_push_settings
    ActionMailer::Base.deliveries.clear
    subscribe(@owner)
    # Her cards would go by text if she'd ticked: only the box stops them. Headless (Delivery), so with her device
    # the card is mailed as well.
    @owner.update!(when_missed: "text", delivery: Delivery::HEADLESS)
  end
  teardown do
    remove_push_settings
    remove_email_settings
    end_journey
  end

  test "unticked, a stranger's text that leads to a send: nothing to her cell; the card by email and an app notice" do
    @listed << { "id" => "9100", "date" => Time.current.utc.strftime("%Y-%m-%d %H:%M:%S"), "type" => "1", "did" => NUMBER, "contact" => STRANGER, "message" => "Text Sam the library is closed" }
    get text_webhook_path(TOKEN, id: "9100", from: STRANGER, to: NUMBER, message: "Text Sam the library is closed")
    settle_jobs
    assert_includes thread_words.last, "Text Sam the library is closed", "the stranger's text reaches her thread"

    card = agent_calls("send_text", { "to" => "4165550123", "body" => "Closed tomorrow." })
    assert card.awaiting_person?
    assert_empty texts_to_owner, "no YES/NO text to her unticked cell"
    assert_empty ApprovalText.all
    mail = ActionMailer::Base.deliveries.select { it.to == [ @owner.email ] }.sole
    assert_equal "#{@agent.name}: #{card.card_title}", mail.subject
    assert_includes mail.body.decoded, "/approvals/#{card.id}"
    notices = enqueued_jobs.select { it["job_class"] == "Push::DeliveryJob" }.map { ActiveJob::Arguments.deserialize(it["arguments"]).last }
    assert_equal [ "needs_you" ], notices.map { it[:kind] }.uniq
  end
end
