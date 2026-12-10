require "test_helper"
require_relative "../../../test_helpers/agent_test_helper"

class Agent::VoiceCall::CallerTest < ActiveSupport::TestCase
  include AgentTestHelper

  # A reader from the preceding release still sees the real retired column.
  class PreviousCall < ActiveRecord::Base
    self.table_name = "agent_voice_calls"
    enum :reach, %w[ stranger owner ].index_by(&:itself), prefix: true
  end

  setup do
    @agent = create_user(email: "operator@example.com").agents.sole
    @member = @agent.workspace.owner_membership
    @member.update!(phone_number: "(416) 555-0100")
  end

  test "one approved member matches every supported spelling without storing the number" do
    [ "+14165550100", "14165550100", "4165550100", "+1 (416) 555-0100" ].each do |number|
      caller = resolve(number)
      assert_equal :verified, caller.stage
      assert_equal @member, caller.member
      assert_equal({ matched_workspace_id: @agent.workspace_id, matched_membership_id: @member.id }, caller.references)
    end
  end

  test "absence, unsupported formats and a different or foreign number cannot identify a member" do
    other = create_user(name: "Robin").personal_workspace
    other.owner_membership.update!(phone_number: "6475550123")
    assert_equal :missing, resolve.stage
    assert_equal :unparseable, resolve("anonymous").stage
    assert_equal :unparseable, resolve("+44 4165550100").stage
    assert_equal :no_match, resolve("+16475550123").stage
    assert_equal :multiple, resolve(nil, "+14165550100").stage
    assert_equal :unverified, resolve("+14165550100", assertion: :unverified).stage
  end

  test "a current check can't replace the original member or promote the stranger" do
    call = record("match", "4165550100")
    stranger = record("stranger", "4165550199")
    assert_equal @member, Agent::VoiceCall::Caller.current(call).member
    assert_not Agent::VoiceCall::Caller.current(stranger).verified?

    @member.update!(phone_number: nil)
    @agent.workspace.memberships.create!(user: create_user(name: "Robin"), role: "member", phone_number: "4165550100")
    assert_not Agent::VoiceCall::Caller.current(call.reload).verified?
    assert_not Agent::VoiceCall::Caller.current(stranger.reload).verified?
  end

  test "the disposable database can be read by old and new callers without rewriting any legacy row" do
    ids = { agent_id: @agent.id, matched_workspace_id: @agent.workspace_id, matched_membership_id: @member.id }
    previous = PreviousCall.create!(**ids, delivery_id: "previous", reach: "owner", caller_assertion_digest: "previous-nonce", body_digest: "previous")
    legacy = PreviousCall.create!(agent_id: @agent.id, delivery_id: "legacy", reach: "owner", body_digest: "legacy")
    guest = PreviousCall.create!(agent_id: @agent.id, delivery_id: "guest", reach: "stranger", body_digest: "guest")
    frozen_rows = [ previous, legacy, guest ].map(&:attributes)

    assert Agent::VoiceCall::Caller.current(Agent::VoiceCall.find(previous.id)).verified?
    assert_not Agent::VoiceCall::Caller.current(Agent::VoiceCall.find(legacy.id)).verified?
    assert_not Agent::VoiceCall::Caller.current(Agent::VoiceCall.find(guest.id)).verified?
    assert_equal frozen_rows, [ previous, legacy, guest ].map { it.reload.attributes }

    current = record("after-rollout", "4165550100")
    assert Agent::VoiceCall::Caller.current(current).verified?
    assert PreviousCall.find(current.id).reach_stranger?, "rollback cannot turn a new decision into a legacy grant"
    assert previous.reload.reach_owner?, "the previous release keeps its own original decision"
  end

  private
    def resolve(*numbers, assertion: :verified)
      Agent::VoiceCall::Caller.resolve(@agent.workspace, numbers.map { VoiceOffer::CallerNumber.parse(it) }, assertion:)
    end

    def record(label, number)
      status, = Agent::VoiceCall.record_offer(@agent, { delivery_id: label, event_id: "event-#{label}", session_id: "live-#{label}",
        body_digest: label }, calling_numbers: [ VoiceOffer::CallerNumber.parse(number) ], caller_assertion_digest: "nonce-#{label}")
      assert_equal :ok, status
      @agent.voice_calls.find_by!(delivery_id: label)
    end
end
