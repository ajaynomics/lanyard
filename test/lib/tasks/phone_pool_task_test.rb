require "test_helper"
require "rake"
require_relative "../../test_helpers/voipms_test_helper"

# phone_pool:adopt, which makes spares of only the numbers named in NUMBERS=,
# each on the voip.ms account and neither ordered here nor an agent's: a dry
# run unless CONFIRM=yes.
class PhonePoolTaskTest < ActiveSupport::TestCase
  include VoipmsTestHelper

  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("phone_pool:adopt")
    install_voipms_settings
    ours = "https://x.test/sms/#{"t" * 32}?id={ID}"
    stub_voipms(status: "success", dids: [ { did: "4165550100", sms_url_callback: "https://other.example/sms/#{"t" * 32}?id={ID}" },
      { did: "4165550101", sms_url_callback: ours }, { did: "4165550102", sms_url_callback: ours }, { did: "4165550104", sms_url_callback: ours } ])
    User.create!(oidc_sub: "self-serve", email: "scout@example.com").start_agent("Scout").update_column(:phone_number, "4165550101")
    PhoneNumberOrder.create!(number: "4165550102", state: "failed")
  end
  teardown { remove_voipms_settings }

  test "only the named numbers are adopted; one not on the account, an agent's or one ordered is skipped" do
    with_setting(:app, :url, "https://x.test") do
      output = run_task(NUMBERS: "4165550100,4165550101,4165550102,4165550103")
      assert_match "Would adopt 4165550100", output
      %w[ 4165550101 4165550102 4165550103 ].each { assert_match "Skipped #{it}", output }
      assert_no_match "4165550104", output, "a number calling back here but not named is left alone"
      assert_not PhoneNumberOrder.spare.exists?, "a dry run adopts nothing"

      assert_match "Adopted 4165550100", run_task(NUMBERS: "4165550100,4165550101,4165550103", CONFIRM: "yes")
    end
    assert_equal [ [ nil, "4165550100" ] ], PhoneNumberOrder.spare.pluck(:agent_id, :number)
  end

  private
    def run_task(**env)
      saved = ENV.to_h.slice("CONFIRM", "NUMBERS")
      %w[ CONFIRM NUMBERS ].each { ENV.delete(it) }
      env.each { |key, value| ENV[key.to_s] = value.to_s }
      capture_io { Rake::Task["phone_pool:adopt"].execute }.first
    ensure
      %w[ CONFIRM NUMBERS ].each { ENV.delete(it) }
      ENV.update(saved)
    end
end
