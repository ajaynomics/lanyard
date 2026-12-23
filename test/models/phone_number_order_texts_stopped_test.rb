require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# A number's STOP list moves with the number, so only one record holds it: the
# agent while she has the number, its order row while it is a spare. STOP and
# START sent to a spare are kept on the spare, and the agent who takes it next
# texts no one who stopped it.
class PhoneNumberOrderTextsStoppedTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper

  MOBILE = "6045550199"
  NUMBER = "4165550100"
  OTHER = "4165550177" # never ordered or a spare

  setup do
    install_voipms_settings
    @forms = stub_voipms
    @spare = PhoneNumberOrder.create!(number: NUMBER, state: "spare")
    @taker = create_user(name: "Bea", email: "bea@example.test").agents.sole
  end

  teardown { remove_voipms_settings }

  test "a STOP sent to agent A still holds when A is deleted and agent B takes the number" do
    before = create_user(name: "Ada", email: "ada@example.test").agents.sole
    assert_equal NUMBER, PhoneNumberOrder.take_spare(before)
    before.update!(phone_number: NUMBER)
    deliver "STOP", to: NUMBER
    assert before.reload.texts_stopped?(MOBILE)

    before.destroy!

    assert_equal [ "spare", [ MOBILE ] ], [ @spare.reload.state, @spare.texts_stopped ], "the spare keeps the list"
    assert_equal NUMBER, PhoneNumberOrder.take_spare(@taker)
    assert @taker.reload.texts_stopped?(MOBILE), "the next agent texts no one who stopped the number"
    assert_equal [], @spare.reload.texts_stopped, "only one record holds the list"
  end

  test "a STOP sent to a spare holds once the spare is given out, and texts no one" do
    deliver "STOP", to: NUMBER

    assert_equal [ MOBILE ], @spare.reload.texts_stopped
    assert_empty @forms.select { it["method"] == "sendSMS" }, "a spare has no agent to answer from"
    assert_equal NUMBER, PhoneNumberOrder.take_spare(@taker)
    assert @taker.reload.texts_stopped?(MOBILE)
    assert_equal [], @spare.reload.texts_stopped
  end

  test "a START sent to a spare clears that number's STOP, and only that one" do
    @spare.update!(texts_stopped: [ MOBILE, "6045550188" ])

    deliver "START", to: NUMBER

    assert_equal [ "6045550188" ], @spare.reload.texts_stopped
  end

  test "an ordinary text to a spare still went nowhere, and is reported so" do
    assert_error_reported(Agent::IncomingText::UnassignedNumber) { deliver "Hello?", to: NUMBER }

    assert_equal [], @spare.reload.texts_stopped
  end

  test "a STOP to an agent whose number an admin set by hand, still listed as a spare, stops her texting" do
    @taker.update!(phone_number: NUMBER)

    deliver "STOP", to: NUMBER

    assert @taker.reload.texts_stopped?(MOBILE)
    assert_equal [], @spare.reload.texts_stopped
  end

  test "a spare an admin gives an agent by hand carries its STOP list to her" do
    @spare.update!(texts_stopped: [ MOBILE ])

    PhoneNumberOrder.taken_by_hand(NUMBER, @taker)

    assert @taker.reload.texts_stopped?(MOBILE)
    assert_equal [ "ordered", [] ], [ @spare.reload.state, @spare.texts_stopped ]
  end

  # However a number left one agent and reached the next, its STOP list goes with it: the list is the number's.
  test "a number typed into an agent's settings, with no order row, keeps its STOPs when she is deleted and it is typed into another's" do
    before = agent_with_number("Ada")
    deliver "STOP", to: OTHER
    before.destroy!

    @taker.update!(phone_number: OTHER)

    assert_refused @taker
  end

  test "a number whose order row no longer names its agent keeps its STOPs when she is deleted" do
    order = PhoneNumberOrder.create!(number: OTHER, state: "ordered")
    before = agent_with_number("Ada")
    deliver "STOP", to: OTHER
    before.destroy!

    assert_equal [ "spare", [ MOBILE ] ], [ order.reload.state, order.texts_stopped ], "it goes back to the pool with its list"
    @taker.update!(phone_number: OTHER)
    assert_refused @taker
    assert_equal [], order.reload.texts_stopped, "only one record holds the list"
  end

  # Her number was changed or removed before a number kept its own list (#1730), so only she holds it as she goes.
  { "changed" => OTHER, "removed" => nil }.each do |how, now|
    test "a number ordered for an agent keeps its STOPs when it was #{how} before and she is deleted" do
      before = moved_on_from_her_order(to: now)

      before.destroy!

      assert_equal [ "spare", [ MOBILE ] ], [ @spare.reload.state, @spare.texts_stopped ]
      assert_equal NUMBER, PhoneNumberOrder.take_spare(@taker)
      assert_refused @taker
      assert_equal [ MOBILE ], PhoneNumberOrder.holding(now).flat_map(&:texts_stopped) if now
    end
  end

  test "an old number of hers that another agent has now takes none of her STOPs, and its own hold" do
    before = moved_on_from_her_order(to: OTHER)
    @taker.update_columns(phone_number: NUMBER, texts_stopped: [ "6045550188" ])

    before.destroy!

    assert_equal [ "6045550188" ], @taker.reload.texts_stopped
    assert_equal [], @spare.reload.texts_stopped, "the number's list is the one its agent holds"
    assert_equal [ MOBILE ], PhoneNumberOrder.holding(OTHER).sole.texts_stopped
  end

  test "a spare typed into an agent's settings brings its STOPs" do
    @spare.update!(texts_stopped: [ MOBILE ])

    @taker.update!(phone_number: NUMBER)

    assert_refused @taker
  end

  test "a number taken off one agent and typed into another's settings brings its STOPs, and the first still texts no one who stopped her" do
    before = agent_with_number("Ada")
    deliver "STOP", to: OTHER
    before.reload.update!(phone_number: nil)

    @taker.update!(phone_number: OTHER)

    assert_refused @taker
    assert before.reload.texts_stopped?(MOBILE)
  end

  test "a STOP sent to a number while no agent has it holds for the agent it is typed into next" do
    agent_with_number("Ada").destroy!
    deliver "STOP", to: OTHER

    @taker.update!(phone_number: OTHER)

    assert_refused @taker
  end

  test "a number from the install's pool, with no order row, brings its STOPs to the agent the pool gives it to" do
    with_setting(:voipms, :pool, [ OTHER ]) do
      before = agent_with_number("Ada")
      deliver "STOP", to: OTHER
      before.destroy!
      @taker.workspace.update_column(:self_serve, true)

      assert @taker.reload.send(:assign_pool_number)
      assert_equal OTHER, @taker.reload.phone_number
      assert_refused @taker
    end
  end

  test "everyone who stopped a number holds, with an agent on it or none, and through an admin making a spare of it" do
    agent_with_number("Ada").tap { deliver "STOP", to: OTHER }.destroy!
    deliver "STOP", to: OTHER, from: "6045550188"
    assert_nil PhoneNumberOrder.unadoptable(OTHER, [ OTHER ]), "it was never ordered here, so it can be adopted, as before"
    PhoneNumberOrder.create!(number: OTHER, state: "spare")
    @spare.destroy!
    @taker.workspace.update_column(:self_serve, true)

    with_setting(:voipms, :pool, []) { assert @taker.reload.send(:claim_pool_number, PhoneNumberOrder.take_spare(@taker)) }

    assert_refused @taker
    assert_equal [ "6045550188", MOBILE ], @taker.reload.texts_stopped.sort
  end

  test "two first STOPs at once to a number no agent has, each in a row of its own, both hold" do
    [ MOBILE, "6045550188" ].each { PhoneNumberOrder.create!(number: OTHER, state: "released", detail: PhoneNumberOrder::KEPT_FOR_STOPS, texts_stopped: [ it ]) }

    @taker.update!(phone_number: OTHER)

    assert_equal [ "6045550188", MOBILE ], @taker.reload.texts_stopped.sort
  end

  test "two STOPs at once to a number with a row already, a spare or one kept for its STOPs, both hold" do
    as_another_stops(NUMBER) { deliver "STOP", to: NUMBER }

    assert_equal [ "6045550188", MOBILE ], @spare.reload.texts_stopped.sort
  end

  test "a STOP that lands as the number is typed into an agent's settings holds for her" do
    @spare.update!(texts_stopped: [ MOBILE ])

    as_another_stops(NUMBER) { @taker.update!(phone_number: NUMBER) }

    assert_equal [ "6045550188", MOBILE ], @taker.reload.texts_stopped.sort
    assert_equal [], @spare.reload.texts_stopped
  end

  test "a STOP that lands as an admin gives the spare by hand holds for the agent who gets it" do
    @spare.update!(texts_stopped: [ MOBILE ])
    stale = PhoneNumberOrder.find(@spare.id)
    PhoneNumberOrder.find(@spare.id).stop_texts("6045550188")

    stale.hand_stops_to(@taker)

    assert_equal [ "6045550188", MOBILE ], @taker.reload.texts_stopped.sort
  end

  test "a STOP to a number no agent had when it came, given to one meanwhile, is hers too" do
    text = Agent::IncomingText.new(id: "sms-late", received: DurableAssistants::Voipms::Received.new(from: MOBILE, to: OTHER, body: "STOP", at: Time.current))
    kept, taker = PhoneNumberOrder.method(:keep_stops), @taker
    PhoneNumberOrder.define_singleton_method(:keep_stops) do |number, stops|
      kept.call(number, stops).tap { Agent.find(taker.id).update_column(:phone_number, number) }
    end
    text.deliver

    assert_refused @taker
  ensure
    PhoneNumberOrder.define_singleton_method(:keep_stops, kept)
  end

  test "an order voip.ms refused holds no list: the number has a row of its own for it" do
    refused = PhoneNumberOrder.create!(number: OTHER, state: "failed")
    agent_with_number("Ada").tap { deliver "STOP", to: OTHER }.destroy!

    assert_equal [], refused.reload.texts_stopped
    @taker.update!(phone_number: OTHER)
    assert_refused @taker
  end

  test "a START to a number no agent has, that sent it STOP before, lets the next agent text it" do
    agent_with_number("Ada").tap { deliver "STOP", to: OTHER }.destroy!
    deliver "START", to: OTHER

    @taker.update!(phone_number: OTHER)

    assert_not @taker.reload.texts_stopped?(MOBILE)
  end

  test "an agent whose number nobody stopped leaves no row behind, and a word that isn't STOP to it is reported as before" do
    agent_with_number("Ada").destroy!

    %w[ START Hello ].each { |word| assert_error_reported(Agent::IncomingText::UnassignedNumber) { deliver word, to: OTHER } }

    assert_equal [ NUMBER ], PhoneNumberOrder.all.map(&:number)
  end

  private
    # What the block reads of a number's rows, another worker's STOP to it has changed by the time it writes.
    def as_another_stops(number)
      real = PhoneNumberOrder.method(:holding)
      PhoneNumberOrder.define_singleton_method(:holding) do |asked|
        real.call(asked).tap { |rows| real.call(number).each { it.stop_texts("6045550188") } if asked == number }
      end
      yield
    ensure
      PhoneNumberOrder.define_singleton_method(:holding, real)
    end

    # An agent whose ordered number, texted STOP, was then changed as it was before a number kept its own list.
    def moved_on_from_her_order(to:)
      create_user(name: "Ada", email: "ada@example.test").agents.sole.tap do |before|
        assert_equal NUMBER, PhoneNumberOrder.take_spare(before)
        before.update!(phone_number: NUMBER)
        deliver "STOP", to: NUMBER
        before.reload.update_columns(phone_number: to)
      end
    end

    def agent_with_number(name) = create_user(name: name, email: "#{name.downcase}@example.test").agents.sole.tap { it.update!(phone_number: OTHER) }

    # What send_text says before anyone is asked: nothing goes, whoever would allow it.
    def assert_refused(agent)
      invocation = agent.reload.conversation.invocations.new(tool_name: "send_text", arguments: { "to" => MOBILE, "body" => "Hello" })
      assert_match "#{MOBILE} texted STOP", Tool::SendText.new(invocation).refusal.to_s
    end

    def deliver(body, to:, from: MOBILE)
      received = DurableAssistants::Voipms::Received.new(from:, to:, body:, at: Time.current)
      Agent::IncomingText.new(id: "sms-#{body}", received:).deliver
    end
end
