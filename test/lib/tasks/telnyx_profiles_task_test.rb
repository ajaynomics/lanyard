require "test_helper"
require "rake"

# telnyx:profiles, run by the operator once a number joins the Telnyx pool:
# each pool number without a profile of its own gets one (Telnyx.give_profile),
# kept on a TelnyxNumber row so a rerun skips it, and the profile stays with the
# number for whichever assistant takes it next. A dry run unless CONFIRM=yes.
# Telnyx.give_profile is a stand-in here; its requests are TelnyxProfileTest's.
class TelnyxProfilesTaskTest < ActiveSupport::TestCase
  Telnyx = DurableAssistants::Telnyx

  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("telnyx:profiles")
    @previous = Rails.application.config.x.telnyx.dup
    Rails.application.config.x.telnyx.replace(api_key: "SyntheticTelnyxKeyForTests", pool: [ "8025550161", "8025550162", "8025550163" ],
      campaign_id: "synthetic-campaign-for-tests")
    given = @given = []
    @give_profile = Telnyx.method(:give_profile)
    Telnyx.define_singleton_method(:give_profile) do |number|
      given << number
      raise DurableAssistants::Carrier::Error.new("Telnyx refused the request (HTTP 422; 10015)", reason: :refused) if number == "8025550162"
      "profile-#{number}"
    end
    registered = @registered = []
    @register_on_campaign = Telnyx.method(:register_on_campaign) if Telnyx.respond_to?(:register_on_campaign)
    Telnyx.define_singleton_method(:register_on_campaign) do |number|
      registered << number
      raise DurableAssistants::Carrier::Error.new("Telnyx refused the request (HTTP 422; 10015)", reason: :refused) if number == "8025550162"
      true
    end
  end

  teardown do
    Telnyx.define_singleton_method(:give_profile, @give_profile)
    if @register_on_campaign
      Telnyx.define_singleton_method(:register_on_campaign, @register_on_campaign)
    else
      Telnyx.singleton_class.remove_method(:register_on_campaign)
    end
    Rails.application.config.x.telnyx.replace(@previous)
  end

  test "a dry run says what it would do, and does nothing" do
    output = run_task

    assert_match "8025550161: would give it a profile of its own (CONFIRM=yes gives it)", output
    assert_empty @given
    assert_equal 0, TelnyxNumber.count
  end

  # A refused number keeps no profile, so no agent may take it (Agent::PhonePool):
  # the run fails, naming it, rather than passing as if every number were ready.
  # The refused number is the middle one, so a run that stopped at its first refusal would leave the last without a profile.
  test "each pool number without a profile gets one, kept on its row; one that has one is left; a refusal fails the run, naming the number, after trying the rest" do
    TelnyxNumber.create!(number: "8025550161", messaging_profile_id: "profile-before")

    output, failure = run_failing_task(CONFIRM: "yes")

    assert_equal [ "8025550162", "8025550163" ], @given, "the number with a profile is never given another; a refusal stops none after it"
    assert_equal({ "8025550161" => "profile-before", "8025550163" => "profile-8025550163" }, TelnyxNumber.pluck(:number, :messaging_profile_id).to_h)
    assert_match "8025550161: has its profile already", output
    assert_match "8025550162: refused: Telnyx refused the request (HTTP 422; 10015)", output
    assert_match "8025550163: given profile profile-8025550163", output
    assert_not_equal 0, failure.status
    assert_equal "Telnyx refused 8025550162, which has no profile of its own, so no agent takes it. Fix it in Telnyx and run this again.", failure.message
    assert_no_match(/skipped/, output + failure.message)

    @given.clear
    _, failure = run_failing_task(CONFIRM: "yes")
    assert_equal [ "8025550162" ], @given, "a rerun tries only the one still without a profile"
    assert_match "8025550162", failure.message
  end

  test "a run with every number given its profile passes" do
    TelnyxNumber.create!(number: "8025550162", messaging_profile_id: "profile-before")

    output = run_task(CONFIRM: "yes")

    assert_equal [ "8025550161", "8025550163" ], @given
    assert_equal 3, TelnyxNumber.count
    assert_equal [ nil, nil, nil ], TelnyxNumber.order(:number).pluck(:registered_at), "profiles leave 10DLC registration for telnyx:register"
    assert_no_match(/refused/, output)
  end

  test "telnyx:register dry run lists unregistered profiled numbers and touches nothing" do
    TelnyxNumber.create!(number: "8025550161", messaging_profile_id: "profile-1", registered_at: Time.current)
    TelnyxNumber.create!(number: "8025550162", messaging_profile_id: "profile-2")

    output = run_task(name: "telnyx:register")

    assert_match "8025550161: registered on campaign already", output
    assert_match "8025550162: would register on campaign (CONFIRM=yes registers it)", output
    assert_match "8025550163: has no profile yet", output
    assert_empty @registered
    assert_nil TelnyxNumber.find_by!(number: "8025550162").registered_at
  end

  test "telnyx:register registers each profiled unregistered number, stamps registered_at, and aborts naming refusals after trying the rest" do
    TelnyxNumber.create!(number: "8025550161", messaging_profile_id: "profile-1", registered_at: 1.day.ago)
    TelnyxNumber.create!(number: "8025550162", messaging_profile_id: "profile-2")
    TelnyxNumber.create!(number: "8025550163", messaging_profile_id: "profile-3")

    output, failure = run_failing_task(name: "telnyx:register", CONFIRM: "yes")

    assert_equal [ "8025550162", "8025550163" ], @registered
    assert_nil TelnyxNumber.find_by!(number: "8025550162").registered_at
    assert TelnyxNumber.find_by!(number: "8025550163").registered_at.present?
    assert TelnyxNumber.registered?("8025550163")
    assert_not TelnyxNumber.registered?("8025550162")
    assert_match "8025550163: registered on campaign", output
    assert_match "8025550162: refused:", output
    assert_not_equal 0, failure.status
    assert_match "8025550162", failure.message
  end

  test "a number is kept once, as ten digits, with its profile" do
    TelnyxNumber.create!(number: "8025550161", messaging_profile_id: "profile-1")

    assert_raises(ActiveRecord::RecordInvalid) { TelnyxNumber.create!(number: "8025550161", messaging_profile_id: "profile-2") }
    assert_raises(ActiveRecord::RecordInvalid) { TelnyxNumber.create!(number: "+18025550164", messaging_profile_id: "profile-3") }
    assert_raises(ActiveRecord::RecordInvalid) { TelnyxNumber.create!(number: "8025550165", messaging_profile_id: "") }
  end

  private
    def run_task(name: "telnyx:profiles", **env)
      saved = ENV["CONFIRM"]
      ENV.delete("CONFIRM")
      env.each { |key, value| ENV[key.to_s] = value }
      task = -> { Rake::Task[name].execute }
      capture_io { block_given? ? yield(task) : task.call }.first
    ensure
      saved.nil? ? ENV.delete("CONFIRM") : ENV["CONFIRM"] = saved
    end

    # The task's output and the exit it ends with (abort: a non-zero status, its message on stderr).
    def run_failing_task(name: "telnyx:profiles", **env)
      failure = nil
      output = run_task(name:, **env) { |task| failure = assert_raises(SystemExit) { task.call } }
      [ output, failure ]
    end
end
