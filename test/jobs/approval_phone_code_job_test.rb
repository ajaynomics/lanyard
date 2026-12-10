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
    perform_enqueued_jobs { ApprovalPhone.ask(@user, "6045550199", agent: @agent) }

    assert_equal 2, sends.size
    assert_equal [ @user.reload.approval_phone.code_text ], texts_in(@forms)
  end

  test "after three failed sends it stops, and the failure is reported once" do
    sends = failing_sends(5)
    assert_error_reported(DurableAssistants::Voipms::Error) do
      perform_enqueued_jobs { ApprovalPhone.ask(@user, "6045550199", agent: @agent) }
    end

    assert_equal 3, sends.size
    assert_empty texts_in(@forms)
  end

  test "a send that may have gone is never sent again: it is reported" do
    sends = []
    DurableAssistants::Voipms.define_singleton_method(:send_text) do |**options|
      sends << options
      raise DurableAssistants::Voipms::Unconfirmed.new(attempt: DurableAssistants::Voipms::Error.new("voip.ms timed out.", reason: :read_timeout))
    end
    assert_error_reported(DurableAssistants::Voipms::Unconfirmed) do
      perform_enqueued_jobs { ApprovalPhone.ask(@user, "6045550199", agent: @agent) }
    end

    assert_equal 1, sends.size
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
