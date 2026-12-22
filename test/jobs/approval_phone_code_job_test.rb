require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# The code that confirms a person's mobile: a send voip.ms refused is tried
# again, up to three times, so a passing failure doesn't leave them waiting.
class ApprovalPhoneCodeJobTest < ActiveJob::TestCase
  include AgentTestHelper, VoipmsTestHelper

  setup do
    install_voipms_settings
    @user = create_user
    @agent = @user.agents.sole
    @agent.update_column(:phone_number, "4165550123")
    @forms = stub_voipms
    @send_text = DurableAssistants::Voipms.method(:send_text)
  end

  teardown do
    DurableAssistants::Voipms.define_singleton_method(:send_text, @send_text)
    remove_voipms_settings
  end

  test "a send that fails is tried again, and the code arrives once" do
    sends = failing_sends(1)
    perform_enqueued_jobs { ApprovalPhone.ask(@user, "6045550199", agent: @agent, text_consent: true) }

    assert_equal 2, sends.size
    assert_equal [ @user.reload.approval_phone.code_text ], texts_in(@forms)
  end

  test "after three failed sends it stops, and the failure is reported once" do
    sends = failing_sends(5)
    assert_error_reported(DurableAssistants::Voipms::Error) do
      perform_enqueued_jobs { ApprovalPhone.ask(@user, "6045550199", agent: @agent, text_consent: true) }
    end

    assert_equal 3, sends.size
    assert_empty texts_in(@forms)
  end

  test "after three failed sends the phone says when its code could not be sent; a later send that goes clears it" do
    freeze_time
    failing_sends(3)
    assert_error_reported(DurableAssistants::Voipms::Error) do
      perform_enqueued_jobs { ApprovalPhone.ask(@user, "6045550199", agent: @agent, text_consent: true) }
    end
    assert_equal Time.current, @user.reload.approval_phone.code_send_failed_at

    perform_enqueued_jobs { ApprovalPhone.ask(@user, "6045550199", agent: @agent, text_consent: true) }
    assert_nil @user.reload.approval_phone.code_send_failed_at
    assert_equal [ @user.approval_phone.code_text ], texts_in(@forms)
  end

  test "a send refused for the day's limit is not tried again: the phone says when, and it is reported once" do
    freeze_time
    with_local_voipms({ status: "limit_reached" }, { status: "limit_reached" }, { status: "limit_reached" }) do |requests|
      assert_error_reported(DurableAssistants::Voipms::Error) do
        perform_enqueued_jobs { ApprovalPhone.ask(@user, "6045550199", agent: @agent, text_consent: true) }
      end

      assert_equal 1, requests.size, "limit_reached can't succeed until tomorrow, so it is never retried"
      assert_equal Time.current, @user.reload.approval_phone.code_send_failed_at
    end
  end

  test "a send that may have gone is never sent again: it is reported" do
    sends = []
    DurableAssistants::Voipms.define_singleton_method(:send_text) do |**options|
      sends << options
      raise DurableAssistants::Voipms::Unconfirmed.new(attempt: DurableAssistants::Voipms::Error.new("voip.ms timed out.", reason: :read_timeout))
    end
    assert_error_reported(DurableAssistants::Voipms::Unconfirmed) do
      perform_enqueued_jobs { ApprovalPhone.ask(@user, "6045550199", agent: @agent, text_consent: true) }
    end

    assert_equal 1, sends.size
    assert_nil @user.reload.approval_phone.code_send_failed_at, "it may have gone, so nothing says it didn't"
  end

  test "a send refused once and then sent never says it failed" do
    sends = failing_sends(1)
    ApprovalPhone.ask(@user, "6045550199", agent: @agent, text_consent: true)
    perform_enqueued_jobs(only: ApprovalPhoneCodeJob)
    assert_equal 1, sends.size
    assert_nil @user.reload.approval_phone.code_send_failed_at, "one refusal is tried again, not a failure"

    perform_enqueued_jobs(only: ApprovalPhoneCodeJob)
    assert_equal 2, sends.size
    assert_equal [ @user.approval_phone.code_text ], texts_in(@forms)
    assert_nil @user.reload.approval_phone.code_send_failed_at
  end

  test "the code text is kept in the agent's thread as texted, without any of its digits, and nothing is texted again" do
    install_sidecar_settings
    create_conversation(@agent)
    kept = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/sent-texts").to_return { |request| kept << request.body; { body: "{}" } }
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    logged = StringIO.new
    previous, Rails.logger = Rails.logger, ActiveSupport::Logger.new(logged)

    with_setting(:app, :url, "https://a.to") do
      perform_enqueued_jobs { ApprovalPhone.ask(@user, "6045550199", agent: @agent, text_consent: true) }

      phone = @user.reload.approval_phone
      assert_equal 2, phone.code_text.scan(phone.code).size, "over https the code is in the text twice: its words and the autofill line"
      assert_equal [ phone.code_text ], texts_in(@forms), "the code went, once"
      assert_match(/confirmation code/i, JSON.parse(kept.sole)["content"])
      assert_no_match(/#{phone.code}/, phone.code_text_masked, "the digits are masked before the text reaches the thread")
      assert_equal phone.code_text.gsub(/\d{6}/, "••••••"), phone.code_text_masked.delete_prefix("A confirmation code, its digits masked: ")
      [ phone.code, phone.code_to_text ].each do |digits|
        assert_no_match(/#{digits}/, kept.sole, "never the code's digits in the thread")
        assert_no_match(/#{digits}/, logged.string, "nor in the log")
      end
    end
  ensure
    Rails.logger = previous if previous
    remove_sidecar_settings
  end

  test "any carrier's day-limit refusal or maybe-sent answer keeps nothing in the thread and is never tried again" do
    install_sidecar_settings
    create_conversation(@agent)
    kept = stub_request(:post, "#{SIDECAR}/v1/conversations/12/sent-texts")
    limit = DurableAssistants::Carrier::Error.new("Telnyx refused it.", reason: :refused, status: DurableAssistants::Carrier::Error::LIMIT_REACHED)
    maybe = DurableAssistants::Carrier::Unconfirmed.new(attempt: DurableAssistants::Carrier::Error.new("Telnyx timed out.", reason: :read_timeout))
    freeze_time

    [ limit, maybe ].each do |refusal|
      sends = []
      DurableAssistants::Voipms.define_singleton_method(:send_text) { |**options| sends << options; raise refusal }
      assert_error_reported(refusal.class) do
        perform_enqueued_jobs { ApprovalPhone.ask(@user, "6045550199", agent: @agent, text_consent: true) }
      end
      assert_equal 1, sends.size, "#{refusal.class} is not tried again"
      failed_at = @user.reload.approval_phone.code_send_failed_at
      refusal == limit ? assert_equal(Time.current, failed_at, "the day-limit refusal says when") : assert_nil(failed_at, "it may have gone")
    end
    assert_not_requested kept
  ensure
    remove_sidecar_settings
  end

  private
    # The first `count` sends fail as voip.ms refusing them; later ones go.
    def failing_sends(count)
      sends, original = [], @send_text
      DurableAssistants::Voipms.define_singleton_method(:send_text) do |**options, &block|
        sends << options
        raise DurableAssistants::Voipms::Error.new("voip.ms refused it.", reason: :refused) if sends.size <= count
        original.call(**options, &block)
      end
      sends
    end
end
