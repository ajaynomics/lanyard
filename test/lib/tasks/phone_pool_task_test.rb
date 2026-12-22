require "test_helper"
require "rake"
require_relative "../../test_helpers/voipms_test_helper"

# phone_pool:adopt, which makes spares of only the numbers named in NUMBERS=,
# each on the voip.ms account and neither ordered here nor an agent's: a dry
# run unless CONFIRM=yes. phone_pool:release, its inverse, takes the spares
# named out of the pool for good: every one a
# spare, or none changes; a dry run unless CONFIRM=yes; no row deleted.
class PhonePoolTaskTest < ActiveSupport::TestCase
  include VoipmsTestHelper

  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("phone_pool:adopt") && Rake::Task.task_defined?("phone_pool:release")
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

  test "release lists the spares, as they are, and changes nothing without CONFIRM=yes" do
    spares = %w[ 4165550105 4165550106 ].map { PhoneNumberOrder.create!(number: it, state: "spare") }

    [ {}, { CONFIRM: "no" }, { CONFIRM: "" }, { CONFIRM: " yes" } ].each do |confirm|
      output = run_task("phone_pool:release", NUMBERS: " 4165550105, ,4165550106 ", **confirm)
      spares.each { assert_match "Would release #{it.number} (spare, order #{it.id})", output }
      assert_match "Run again with CONFIRM=yes to release them.", output
    end
    assert_equal %w[ spare spare ], spares.map { it.reload.state }
    assert_equal [ nil, nil ], spares.map(&:detail)
  end

  test "release with CONFIRM=yes lists them first, then takes them out of the pool for good, keeping each row" do
    spares = %w[ 4165550105 4165550106 ].map { PhoneNumberOrder.create!(number: it, state: "spare") }
    other = PhoneNumberOrder.create!(number: "4165550107", state: "spare")

    output = travel_to(Time.utc(2026, 12, 18, 19, 0, 0)) do
      run_task("phone_pool:release", NUMBERS: "4165550105,4165550106", CONFIRM: "yes", BY: "ops-test")
    end

    listed = spares.map { output.index("Releasing #{it.number} (spare, order #{it.id})") }
    assert listed.all?, output
    assert_operator listed.max, :<, output.index("Released 2 numbers: take_spare never gives them out."), output
    assert_equal [ "released" ] * 2, spares.map { it.reload.state }
    assert_equal [ "released by ops-test at 2026-12-18T19:00:00Z: call box" ] * 2, spares.map(&:detail)
    assert_equal "spare", other.reload.state, "a spare not named is left alone"
    assert_equal 4, PhoneNumberOrder.count, "no row is deleted: the setup's failed order and these three"
  end

  test "release takes its reason from REASON" do
    spare = PhoneNumberOrder.create!(number: "4165550105", state: "spare")

    run_task("phone_pool:release", NUMBERS: "4165550105", CONFIRM: "yes", BY: "ops-test", REASON: "the test line")

    assert_match(/\Areleased by ops-test at \d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ: the test line\z/, spare.reload.detail)
  end

  test "release refuses the whole list, changing nothing, when one named is an agent's, unknown or no spare" do
    agent = User.create!(oidc_sub: "ordered", email: "wren@example.com").start_agent("Wren")
    spare = PhoneNumberOrder.create!(number: "4165550105", state: "spare")
    PhoneNumberOrder.create!(number: "4165550108", state: "ordered", agent:)
    PhoneNumberOrder.create!(number: "4165550109", state: "released")

    {
      "4165550101" => "an agent's number", "4165550108" => "an agent's number", "4165550102" => "not a spare here",
      "4165550109" => "not a spare here", "4165550199" => "not a spare here"
    }.each do |number, reason|
      error = assert_raises(SystemExit) { run_task("phone_pool:release", NUMBERS: "4165550105,#{number}", CONFIRM: "yes", BY: "ops-test") }
      assert_match "Nothing was released. Refused: #{number} (#{reason})", error.message
    end
    assert_equal [ "spare", nil ], [ spare.reload.state, spare.detail ]
    assert_equal %w[ ordered failed released ], %w[ 4165550108 4165550102 4165550109 ].map { |number| PhoneNumberOrder.all.find { it.number == number }.state }
  end

  test "release names the shell's user without BY=, and a number named twice is released once" do
    spare = PhoneNumberOrder.create!(number: "4165550105", state: "spare")

    output = run_task("phone_pool:release", NUMBERS: "4165550105,4165550105", CONFIRM: "yes", USER: "shell-user")

    assert_equal 1, output.scan("Releasing 4165550105").size
    assert_match "Released 1 number: take_spare never gives them out.", output
    assert_match(/\Areleased by shell-user at .+: call box\z/, spare.reload.detail)
  end

  # A spare taken between the check and the release (take_spare, at a sign-up) undoes the rest, loudly.
  test "a release whose number is no longer a spare by then releases none of them" do
    spares = %w[ 4165550105 4165550106 ].map { PhoneNumberOrder.create!(number: it, state: "spare") }

    error = assert_raises(ArgumentError) { PhoneNumberOrder.release(%w[ 4165550105 4165550199 4165550106 ], detail: "released by ops-test") }

    assert_equal "4165550199 is no longer a spare; nothing was released", error.message
    assert_equal [ [ "spare", nil ] ] * 2, spares.map { [ it.reload.state, it.detail ] }
  end

  test "release refuses an empty list" do
    [ "", " , ," ].each do |numbers|
      error = assert_raises(SystemExit) { run_task("phone_pool:release", NUMBERS: numbers, CONFIRM: "yes") }
      assert_match "Name the numbers to release: NUMBERS=4165550100,4165550101", error.message
    end
  end

  private
    KEYS = %w[ CONFIRM NUMBERS BY REASON USER ].freeze

    def run_task(task = "phone_pool:adopt", **env)
      saved = ENV.to_h.slice(*KEYS)
      KEYS.each { ENV.delete(it) }
      env.each { |key, value| ENV[key.to_s] = value.to_s }
      capture_io { Rake::Task[task].execute }.first
    ensure
      KEYS.each { ENV.delete(it) }
      ENV.update(saved)
    end
end
