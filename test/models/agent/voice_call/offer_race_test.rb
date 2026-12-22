require "test_helper"
require_relative "../../../test_helpers/agent_test_helper"

# Two deliveries of one call's offer, on two connections at once. PostgreSQL lets both read
# "no call yet" before either writes; SQLite's immediate transaction holds the second back.
class Agent::VoiceCall::OfferRaceTest < ActiveSupport::TestCase
  include AgentTestHelper
  self.use_transactional_tests = false
  # How long a check waits for another thread to get somewhere. Generous, because
  # a busy CI host can take seconds to schedule a thread; a passing run never waits it out.
  WAIT = 15
  OFFER = { delivery_id: "race", event_id: "event-race", session_id: "live-race", body_digest: "race" }.freeze

  setup do
    @user = create_user(name: "Race Owner", email: "race-owner@example.test")
    @agent = @user.agents.sole
    @entered, @release, @threads = Queue.new, Queue.new, []
  end

  teardown do
    4.times { @release << true }
    @threads.each { it.join(WAIT) || it.kill }
    Agent::VoiceCall.where(agent_id: @agent&.id).delete_all
    @user&.destroy!
  end

  test "the same offer racing on two connections is answered ok twice and recorded once" do
    each_offer_held_after_its_read do
      offer_from_another_connection
      assert @entered.pop(timeout: WAIT), "the first offer did not read"
      offer_from_another_connection
      assert @entered.pop(timeout: WAIT), "the second offer did not read before the first wrote" if postgresql?
      2.times { @release << true }
      @threads.each { assert it.join(WAIT), "an offer did not finish once released" }
    end

    assert_equal [ [ :ok, :replayed_offer ], [ :ok, :unverified ] ], @threads.map(&:value).sort
    assert_equal 1, Agent::VoiceCall.where(session_id: OFFER[:session_id]).count
  end

  test "an offer whose write is refused again after its one retry raises, and reads no third time" do
    resolve, reads = Agent::VoiceCall::Caller.method(:resolve), 0
    Agent::VoiceCall::Caller.define_singleton_method(:resolve) do |*|
      reads += 1
      raise "read #{reads} times" if reads > 2
      raise ActiveRecord::RecordNotUnique, "another offer took this call"
    end

    assert_raises(ActiveRecord::RecordNotUnique) { record_offer }
    assert_equal 2, reads
    assert_not Agent::VoiceCall.exists?(session_id: OFFER[:session_id])
  ensure
    Agent::VoiceCall::Caller.define_singleton_method(:resolve, resolve)
  end

  private
    # Caller.resolve runs after record_offer's read and before its write: each offer waits there to be released.
    def each_offer_held_after_its_read
      resolve, entered, release = Agent::VoiceCall::Caller.method(:resolve), @entered, @release
      Agent::VoiceCall::Caller.define_singleton_method(:resolve) do |*args, **options|
        entered << true
        raise "the offer was never released" unless release.pop(timeout: WAIT)
        resolve.call(*args, **options)
      end
      yield
    ensure
      Agent::VoiceCall::Caller.define_singleton_method(:resolve, resolve)
    end

    def postgresql? = Agent::VoiceCall.connection_pool.db_config.adapter == "postgresql"

    def offer_from_another_connection
      thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection { record_offer }
      end
      thread.report_on_exception = false
      @threads << thread
    end

    def record_offer
      Agent::VoiceCall.record_offer(Agent.find(@agent.id), OFFER,
        calling_numbers: [ VoiceOffer::CallerNumber.parse("4165550100") ], caller_assertion_digest: nil)
    end
end
