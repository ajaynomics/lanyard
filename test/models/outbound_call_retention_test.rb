require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/wav_test_helper"

# A deleted agent's placed calls, transcript and audio, outlive it by OutboundCall::KEPT_AFTER_AGENT.
# Deleting the agent, alone or in a person's purge, detaches each call from its thread and stamps agent_deleted_at in
# the same transaction; OutboundCallPurgeJob, every day, removes those past 90 days. A live agent's calls stay.
class OutboundCallRetentionTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include AgentTestHelper
  include WavTestHelper

  setup do
    install_sidecar_settings
    @user = create_user(name: "Maya", email: "maya@example.test")
    @agent = @user.agents.sole
    @call = placed(@agent, "call_1")
    @other = create_user(name: "Robin", email: "robin@example.test").agents.sole
    @live = placed(@other, "call_2")
  end

  teardown { remove_sidecar_settings }

  test "deleting an agent keeps its calls, transcript and audio, out of any thread, stamped when it went" do
    freeze_time do
      @agent.destroy!

      @call.reload
      assert_nil @call.invocation_id
      assert_equal Time.current, @call.agent_deleted_at
      assert_equal LINES, @call.transcript
      assert_equal wav, @call.audio.download
      assert_not Invocation.exists?(call_id: "call_1") # tenancy-ok: the test checks the agent's own card went
    end
    assert_nil @live.reload.agent_deleted_at, "another agent's call is untouched"
    assert_equal "call_2", @live.invocation.call_id
  end

  test "the stamp is in the agent's own transaction: rolled back, the call is still the agent's" do
    ActiveRecord::Base.transaction do
      @agent.destroy!
      raise ActiveRecord::Rollback
    end

    assert_equal [ @call.invocation_id, nil ], @call.reload.then { [ it.invocation_id, it.agent_deleted_at ] }
  end

  test "a person's purge keeps her agent's calls the same way" do
    freeze_time do
      User::Purge.new(@user).purge!

      assert_not User.exists?(@user.id) # tenancy-ok: the test checks the purged person went
      @call.reload
      assert_equal [ nil, Time.current ], [ @call.invocation_id, @call.agent_deleted_at ]
      assert @call.audio.attached?
    end
  end

  test "a deleted agent's call, its thread gone, is not reported and calls nothing" do
    @call.update!(ended_at: 1.minute.ago, reported_at: nil)
    @agent.destroy!

    assert_nothing_raised { OutboundCallReportJob.perform_now(@call.reload, give_up: true) }
    assert_nil @call.reload.reported_at
  end

  test "the daily job keeps a deleted agent's call 89 days, and removes it and its audio after 90" do
    @agent.destroy!
    blob = @call.reload.audio.blob

    travel 89.days
    perform_enqueued_jobs { OutboundCallPurgeJob.perform_now }
    assert OutboundCall.exists?(@call.id), "kept at day 89" # tenancy-ok: the test checks the call itself
    assert ActiveStorage::Blob.exists?(blob.id)

    travel 1.day + 1.second
    perform_enqueued_jobs { OutboundCallPurgeJob.perform_now }
    assert_not OutboundCall.exists?(@call.id), "removed after day 90" # tenancy-ok: the test checks the call itself
    assert_not ActiveStorage::Blob.exists?(blob.id), "its audio with it"

    assert OutboundCall.exists?(@live.id), "a live agent's call, however old, stays" # tenancy-ok: the test checks the call itself
    assert @live.reload.audio.attached?
  end

  # Only a deleted agent's call may be without its card (outbound_call.rb:40).
  test "a live call needs its card; a deleted agent's call is valid without one" do
    @live.invocation = nil
    assert_not @live.valid?
    assert_includes @live.errors.details[:invocation], { error: :blank }

    @live.agent_deleted_at = Time.current
    assert @live.valid?, @live.errors.full_messages.to_sentence
  end

  test "the purge runs every day" do
    schedule = YAML.load_file(Rails.root.join("config/recurring.yml"), aliases: true).fetch("production")
    assert_equal "OutboundCallPurgeJob", schedule.dig("outbound_call_purge", "class")
    assert_match(/\Aevery day/, schedule.dig("outbound_call_purge", "schedule"))
  end

  private
    LINES = [ { "speaker" => "agent", "at" => 0, "words" => "Hello." }, { "speaker" => "other", "at" => 900, "words" => "Hi." } ].freeze

    def placed(agent, call_id)
      conversation = create_conversation(agent, durable_id: call_id.delete_prefix("call_"))
      invocation = conversation.invocations.create!(task_id: "7", call_id:, tool_name: "place_call",
        arguments: { "number" => "15555550123", "purpose" => "Say hello." }, digest: "a" * 64, state: :succeeded)
      OutboundCall.create!(invocation:, purpose: "Say hello.", transcript: LINES, ended_at: 1.minute.ago, reported_at: 1.minute.ago,
        created_at: 200.days.ago).tap { it.audio.attach(io: StringIO.new(wav), filename: "call-#{call_id}.wav", content_type: "audio/wav") }
    end
end
