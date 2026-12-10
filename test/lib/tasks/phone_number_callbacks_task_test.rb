require "test_helper"
require "rake"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/voipms_test_helper"

# phone_numbers:reset_sms_callbacks points each agent's number's text callback
# at the install's current one (PhoneNumberOrder.sms_callback), as a new
# number's is set: it says what it would do unless CONFIRM=yes.
class PhoneNumberCallbacksTaskTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper

  TOKEN = "t" * 32
  CALLBACK = "https://agents.example.test/sms/#{TOKEN}?id={ID}&from={FROM}&to={TO}&message={MESSAGE}".freeze

  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("phone_numbers:reset_sms_callbacks")
    install_voipms_settings
    @forms = stub_voipms(status: "success")
    create_user(name: "Robin").agents.sole.update!(phone_number: "4165550101")
    create_user(name: "Theo").agents.sole.update!(phone_number: "4165550102")
    create_user(name: "Sam")
  end

  teardown { remove_voipms_settings }

  test "a dry run says what it would set, and asks voip.ms nothing" do
    out = with_callback { run_task(CONFIRM: nil) }

    assert_match "4165550101: would set its text callback (CONFIRM=yes sets it)", out
    assert_match "4165550102: would set its text callback", out
    assert_empty @forms
  end

  test "confirmed, it sets each agent's number's text callback once, as a new number's is set" do
    out = with_callback { run_task(CONFIRM: "yes") }

    assert_equal [ [ "setSMS", "4165550101", "1", CALLBACK ], [ "setSMS", "4165550102", "1", CALLBACK ] ],
      @forms.map { it.values_at("method", "did", "url_callback_enable", "url_callback") }.sort
    assert_match "4165550101: its text callback is set", out
  end

  test "without the install's token or address it sets nothing" do
    with_setting(:app, :url, "https://agents.example.test") do
      assert_raises(SystemExit) { run_task(CONFIRM: "yes") }
    end
    assert_empty @forms
  end

  private
    def with_callback(&block)
      with_setting(:app, :url, "https://agents.example.test") { with_setting(:voipms, :sms_token, TOKEN, &block) }
    end

    def run_task(**env)
      saved = ENV["CONFIRM"]
      env.each { |key, value| value.nil? ? ENV.delete(key.to_s) : ENV[key.to_s] = value }
      capture_io { Rake::Task["phone_numbers:reset_sms_callbacks"].execute }.first
    ensure
      saved.nil? ? ENV.delete("CONFIRM") : ENV["CONFIRM"] = saved
    end
end
