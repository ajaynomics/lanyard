require "test_helper"

# An order whose buy request timed out is "unknown": voip.ms may have bought
# the number anyway. It is settled by asking voip.ms whether the account now
# lists the number, never by buying again. voip.ms is a stand-in here.
class PhoneNumberOrderSettleTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  STUBBED = %i[ account_numbers enable_sms order_number configured? send_text ].freeze

  setup do
    @owner = User.create!(oidc_sub: "self-serve", email: "scout@example.com")
    @agent = @owner.start_agent("Scout")
    @order = PhoneNumberOrder.create!(agent: @agent, number: "4165550150", state: "unknown", detail: "timed out")
    @calls, @listed, @pushed = [], [], []
    @originals = STUBBED.index_with { DurableAssistants::Voipms.method(it) }
    @deliver = Push.method(:deliver)
    stub_voipms
    stub_push
  end

  teardown do
    @originals.each { |name, original| DurableAssistants::Voipms.define_singleton_method(name, original) }
    Push.define_singleton_method(:deliver, @deliver)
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
      perform_enqueued_jobs { PhoneNumberOrderSettleJob.perform_later(@order) }
    end

    assert @order.reload.failed?
    assert_nil @agent.reload.phone_number
    assert_operator @calls.count([ :account_numbers ]), :>, 1, "asked again before giving up"
    assert_equal [ @owner ], @pushed.map(&:first)
  end

  test "settling never places a buy request, whether or not the number is listed" do
    perform_enqueued_jobs { PhoneNumberOrderSettleJob.perform_later(@order) }
    assert @order.reload.failed?

    listed = PhoneNumberOrder.create!(agent: @owner.start_agent("Pip"), number: "4165550151", state: "unknown")
    @listed << "4165550151"
    PhoneNumberOrderSettleJob.perform_now(listed)
    assert listed.reload.ordered?

    assert_not_includes @calls.map(&:first), :order_number
  end

  test "a settled number texts a confirmed owner's welcome once; a second settle sends nothing" do
    ApprovalPhone.create!(user: @owner, agent: @agent, number: "6045550152", confirmed_at: Time.current)
    @listed << "4165550150"

    perform_enqueued_jobs(only: [ PhoneNumberOrderSettleJob, WelcomeJob ]) do
      PhoneNumberOrderSettleJob.perform_later(@order)
      PhoneNumberOrderSettleJob.perform_later(@order)
    end

    assert_equal [ [ :send_text, "4165550150", "6045550152" ] ] * 2, @calls.select { it.first == :send_text }, "the hello, in its two texts"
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

  test "orders already unknown are settled by the rake task" do
    Rails.application.load_tasks unless Rake::Task.task_defined?("phone_numbers:settle_unknown")
    assert_enqueued_with(job: PhoneNumberOrderSettleJob, args: [ @order ]) { assert_output(/Order #{@order.id}/) { Rake::Task["phone_numbers:settle_unknown"].execute } }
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

    def stub_push
      pushed = @pushed
      Push.define_singleton_method(:deliver) { |user, **notice| pushed << [ user, notice ] }
    end
end
