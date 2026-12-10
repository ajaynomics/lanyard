require "test_helper"
require_relative "../test_helpers/voipms_test_helper"

# voip.ms's SMS URL callback: the install's token admits it, and then what it
# says the text was is read as it came. Without the token, nothing is read.
class TextWebhooksControllerTest < ActionDispatch::IntegrationTest
  include VoipmsTestHelper, ActiveJob::TestHelper

  TOKEN = "t" * 40

  setup { install_voipms_settings }
  teardown { remove_voipms_settings }

  test "the install's token admits a notice; its id, words, sender and number are queued as they came" do
    freeze_time
    with_setting(:voipms, :sms_token, TOKEN) do
      assert_enqueued_with(job: ApprovalTextReplyJob, args: [ "1234567", { from: "6045550199", to: "4165550123", body: "YES 1234", at: Time.current } ]) do
        get text_webhook_path(TOKEN, id: "1234567", from: "6045550199", to: "4165550123", message: "YES 1234", date: "2026-12-05 09:00:00")
      end
      assert_response :success
      assert_equal "ok", response.body
    end
  end

  # An older number's callback, or an MMS's, leaves the words out: they are read back by the id.
  test "a notice without its words, or without its sender or number, queues what it has for the words to be read back" do
    with_setting(:voipms, :sms_token, TOKEN) do
      assert_enqueued_with(job: ApprovalTextReplyJob, args: [ "1", { from: "6045550199", to: "4165550123" } ]) do
        get text_webhook_path(TOKEN, id: "1", from: "6045550199", to: "4165550123", message: "")
      end
      assert_enqueued_with(job: ApprovalTextReplyJob, args: [ "2" ]) { get text_webhook_path(TOKEN, id: "2", message: "YES 1234") }
      assert_enqueued_with(job: ApprovalTextReplyJob, args: [ "3" ]) { get text_webhook_path(TOKEN, id: "3", from: "Robin", to: "4165550123", message: "YES 1234") }
    end
  end

  # The token is what makes the words trusted: anyone can call the address.
  test "a text's words on a wrong token, or none, are not trusted: 404, and nothing is queued" do
    with_setting(:voipms, :sms_token, TOKEN) do
      assert_no_enqueued_jobs { get text_webhook_path("x" * 40, id: "1234567", from: "6045550199", to: "4165550123", message: "YES 1234") }
      assert_response :not_found
    end
    with_setting(:voipms, :sms_token, nil) do
      assert_no_enqueued_jobs { get text_webhook_path("x" * 40, id: "1234567", from: "6045550199", to: "4165550123", message: "YES 1234") }
      assert_response :not_found
    end
  end

  test "a notice with no id, or one that isn't voip.ms's kind of id, is taken and nothing is read" do
    with_setting(:voipms, :sms_token, TOKEN) do
      [ {}, { id: "" }, { id: "0" }, { id: "12a" }, { id: "-5" }, { id: "1" * 19 } ].each do |params|
        assert_no_enqueued_jobs { get text_webhook_path(TOKEN, params) }
        assert_response :success
      end
    end
  end

  test "a wrong token, none, or a short one set on the install gets 404 and queues nothing" do
    with_setting(:voipms, :sms_token, TOKEN) do
      assert_no_enqueued_jobs { get text_webhook_path("x" * 40, id: "1234567") }
      assert_response :not_found
    end
    with_setting(:voipms, :sms_token, nil) do
      assert_no_enqueued_jobs { get text_webhook_path("x" * 40, id: "1234567") }
      assert_response :not_found
    end
    with_setting(:voipms, :sms_token, "short") do
      assert_no_enqueued_jobs { get text_webhook_path("short", id: "1234567") }
      assert_response :not_found
    end
  end

  test "it answers GET only" do
    with_setting(:voipms, :sms_token, TOKEN) do
      assert_no_enqueued_jobs { post text_webhook_path(TOKEN), params: { id: "1234567" } }
      assert_response :not_found
    end
  end
end
