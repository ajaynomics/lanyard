require "test_helper"
require_relative "../test_helpers/push_test_helper"

# An order whose buy request timed out is "unknown": voip.ms may have bought
# the number anyway. It is settled by asking voip.ms whether the account now
# lists the number, never by buying again. voip.ms is a stand-in here.
class PhoneNumberOrderSettleTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include PushTestHelper

  STUBBED = %i[ account_numbers enable_sms order_number configured? send_text ].freeze

  setup do
    install_push_settings
    @owner = User.create!(oidc_sub: "self-serve", email: "scout@example.com")
    subscribe(@owner)
    @agent = @owner.start_agent("Scout")
    @order = PhoneNumberOrder.create!(agent: @agent, number: "4165550150", state: "unknown", detail: "timed out")
    @calls, @listed = [], []
    @originals = STUBBED.index_with { DurableAssistants::Voipms.method(it) }
    stub_voipms
  end

  teardown do
    @originals.each { |name, original| DurableAssistants::Voipms.define_singleton_method(name, original) }
    remove_push_settings
  end

  test "an unknown order whose number is listed becomes ordered: the agent has the number and texts are on" do
    @listed << "4165550150"

    perform_enqueued_jobs { PhoneNumberOrderSettleJob.perform_later(@order) }

    assert @order.reload.ordered?
    assert_equal "4165550150", @agent.reload.phone_number
    assert_includes @calls, [ :enable_sms, "4165550150" ]
  end

  test "an unknown order whose number isn't listed is tried again, then failed, and the person and an admin are told" do
    assert_error_reported(PhoneNumberOrder::NotSettled) do
      perform_enqueued_jobs(except: Push::DeliveryJob) { PhoneNumberOrderSettleJob.perform_later(@order) }
    end

    assert @order.reload.failed?
    assert_nil @agent.reload.phone_number
    assert_operator @calls.count([ :account_numbers ]), :>, 1, "asked again before giving up"
    pushed = enqueued_jobs.select { it["job_class"] == "Push::DeliveryJob" }.map { ActiveJob::Arguments.deserialize(it["arguments"]).first }
    assert_equal [ @owner ], pushed
  end

  test "settling never places a buy request, whether or not the number is listed" do
    perform_enqueued_jobs(except: Push::DeliveryJob) { PhoneNumberOrderSettleJob.perform_later(@order) }
    assert @order.reload.failed?

    listed = PhoneNumberOrder.create!(agent: @owner.start_agent("Pip"), number: "4165550151", state: "unknown")
    @listed << "4165550151"
    PhoneNumberOrderSettleJob.perform_now(listed)
    assert listed.reload.ordered?

    assert_not_includes @calls.map(&:first), :order_number
  end

  test "a settled number texts a confirmed owner's welcome once; a second settle sends nothing" do
    ApprovalPhone.create!(user: @owner, agent: @agent, number: "6045550152", confirmed_at: Time.current, texts_agreed_at: Time.current)
    @listed << "4165550150"

    perform_enqueued_jobs(only: [ PhoneNumberOrderSettleJob, WelcomeJob ]) do
      PhoneNumberOrderSettleJob.perform_later(@order)
      PhoneNumberOrderSettleJob.perform_later(@order)
    end

    assert_equal [ [ :send_text, "4165550150", "6045550152" ] ], @calls.select { it.first == :send_text }, "the one confirmation (ruling 3)"
    assert @owner.reload.welcomed_at
  end

  test "a buy request that times out has the order settled a minute later" do
    DurableAssistants::Voipms.define_singleton_method(:order_number) do |*, **|
      raise DurableAssistants::Voipms::Error.new("timed out waiting for a response", reason: :unreachable)
    end
    order = PhoneNumberOrder.create!(agent: @owner.start_agent("Pip"), number: "4165550151")

    assert_enqueued_with(job: PhoneNumberOrderSettleJob, args: [ order ]) { order.buy(DurableAssistants::Voipms) }
    assert order.reload.unknown?
  end

  test "a buy whose enable_sms fails enqueues PhoneNumberOrderSettleJob instead of stranding the number" do
    calls = @calls
    DurableAssistants::Voipms.define_singleton_method(:enable_sms) do |number, callback: nil|
      calls << [ :enable_sms, number ]
      raise DurableAssistants::Voipms::Error.new("voip.ms refused the request (HTTP 200; invalid_did)", reason: :refused)
    end
    order = PhoneNumberOrder.create!(agent: @owner.start_agent("Pip"), number: "4165550151")

    assert_enqueued_with(job: PhoneNumberOrderSettleJob, args: [ order ]) do
      assert_raises(DurableAssistants::Voipms::Error) { order.buy(DurableAssistants::Voipms) }
    end
    assert order.reload.unknown?
  end

  test "a settle whose enable_sms keeps failing tells the owner and keeps the held number counted toward the cap" do
    @listed << "4165550150"
    calls = @calls
    DurableAssistants::Voipms.define_singleton_method(:enable_sms) do |number, callback: nil|
      calls << [ :enable_sms, number ]
      raise DurableAssistants::Voipms::Error.new("voip.ms refused the request (HTTP 200; invalid_did)", reason: :refused)
    end

    perform_enqueued_jobs(except: Push::DeliveryJob) { PhoneNumberOrderSettleJob.perform_later(@order) }

    pushed = enqueued_jobs.select { it["job_class"] == "Push::DeliveryJob" }
    assert_equal [ @owner ], pushed.map { ActiveJob::Arguments.deserialize(it["arguments"]).first }
    assert_equal "#{@agent.name} has no phone number yet", pushed.sole["arguments"].last["title"]
    assert_equal 6, @calls.count([ :enable_sms, "4165550150" ])
    assert @order.reload.unknown?
    assert_equal 1, PhoneNumberOrder.held(DurableAssistants::Voipms)
  end

  private
    def stub_voipms
      calls, listed = @calls, @listed
      DurableAssistants::Voipms.define_singleton_method(:account_numbers) { calls << [ :account_numbers ]; listed.dup }
      DurableAssistants::Voipms.define_singleton_method(:enable_sms) { |number, callback: nil| calls << [ :enable_sms, number ] }
      DurableAssistants::Voipms.define_singleton_method(:order_number) { |number, **| calls << [ :order_number, number ]; number }
      DurableAssistants::Voipms.define_singleton_method(:configured?) { |account = nil| true }
      DurableAssistants::Voipms.define_singleton_method(:send_text) { |from:, to:, body:, account: nil| calls << [ :send_text, from, to ] }
    end
end
