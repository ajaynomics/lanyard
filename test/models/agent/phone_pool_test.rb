require "test_helper"
require_relative "../../test_helpers/voipms_test_helper"

class Agent::PhonePoolTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper, VoipmsTestHelper
  FIRST = "2125550100"
  SECOND = "2125550101"
  TELNYX_SPARE = "6475550123"
  TELNYX_UNREADY = "6475550124"

  setup do
    @owner = User.create!(oidc_sub: "self-serve", email: "scout@example.com", username: "scout")
    @workspace = @owner.personal_workspace
    @workspace.update!(self_serve: true)
    # Ready for a number (Agent#ready_for_number?): a mobile given, on an install without the sign-up card.
    ApprovalPhone.hold(@owner, "6045550199", agent: User.create!(oidc_sub: "texter", email: "texter@example.com").start_agent("Texter"), text_consent: true)
  end

  test "a person not yet ready holds no number of the pool; the step that first needs one takes it" do
    @owner.approval_phone.destroy!
    with_setting(:voipms, :pool, [ FIRST ]) do
      agent = @owner.start_agent("Scout")
      assert_nil agent.reload.phone_number

      ApprovalPhone.hold(@owner, "6045550199", agent: agent, text_consent: true)
      assert agent.take_spare_number
      assert_equal FIRST, agent.reload.phone_number
    end
  end

  test "the first self-serve agent has an address only where the install has mail" do
    with_setting(:mail, :domain, "agents.example") do
      with_setting(:mail, :smtp_address, nil) do
        @owner.start_starter
        agent = @workspace.agents.sole
        assert_nil agent.email_address

        with_setting(:mail, :smtp_address, "smtp.agents.example") do
          assert_equal "assistant.scout@agents.example", agent.email_address
        end
      end
    end
  end

  test "a person not yet ready is given nothing at the card's step either: the pool number stays free and nothing is ordered" do
    @owner.approval_phone.destroy!
    with_setting(:voipms, :pool, [ FIRST ]) do
      agent = @owner.start_agent("Scout")

      assert_no_enqueued_jobs(only: PhoneNumberOrderJob) { assert_not agent.take_spare_number }
      assert_nil agent.reload.phone_number
      assert_not Agent.exists?(phone_number: FIRST) # tenancy-ok: a number can belong to only one agent across the install
    end
  end

  test "a self-serve agent takes the first valid number not used in any workspace" do
    existing = other_owner.start_agent("Existing")
    existing.update!(phone_number: FIRST)

    with_setting(:voipms, :pool, [ "0125550100", FIRST, SECOND, "2125550102" ]) do
      agent = @owner.start_agent("Scout")
      assert_equal SECOND, agent.phone_number
      assert_equal SECOND, agent.reload.phone_number
      assert_equal FIRST, existing.reload.phone_number
    end
  end

  test "in a self-serve workspace the pool is the only way an agent gets a number" do
    with_setting(:voipms, :pool, [ FIRST, SECOND ]) do
      agent = @owner.start_agent("Scout")
      assert_equal FIRST, agent.reload.phone_number

      assert_raises(ActiveRecord::RecordInvalid) { agent.update!(phone_number: SECOND) }
      assert_includes agent.errors[:phone_number], Agent::NUMBER_FROM_POOL
      assert_equal FIRST, agent.reload.phone_number

      by_hand = @workspace.agents.build(agent.attributes.slice(*%w[ user_id instructions model thinking_level time_zone ]).merge(name: "Pip", phone_number: SECOND))
      assert_not by_hand.save
      assert_includes by_hand.errors[:phone_number], Agent::NUMBER_FROM_POOL
      assert_not Agent.exists?(phone_number: SECOND) # tenancy-ok: a number can belong to only one agent across the install
    end
  end

  test "an empty pool leaves a new agent without a number and does not backfill it" do
    agent = nil
    log = capture_log { agent = @owner.start_agent("Scout") }
    assert_nil agent.phone_number
    assert_match(/phone pool is empty/, log)

    with_setting(:voipms, :pool, [ FIRST ]) do
      agent.update!(title: "Scout")
      assert_nil agent.reload.phone_number
    end
  end

  test "an exhausted pool leaves the agent without a number and logs no phone number" do
    with_setting(:voipms, :pool, [ FIRST ]) do
      @owner.start_agent("Scout")
      log = capture_log { assert_nil @owner.start_agent("Pip").phone_number }

      assert_match(/phone pool is exhausted/, log)
      assert_not_includes log, FIRST
    end
  end

  test "an agent outside self-serve is not assigned a number from the pool" do
    with_setting(:voipms, :pool, [ FIRST ]) do
      assert_nil other_owner.start_agent("Existing").phone_number
    end
  end

  test "a competing claim on the first number falls through to the next" do
    existing = other_owner.start_agent("Existing")
    with_setting(:voipms, :pool, [ FIRST, SECOND ]) do
      agent = take_first_number_during_lookup(existing) { @owner.start_agent("Scout") }

      assert_equal FIRST, existing.reload.phone_number
      assert_equal SECOND, agent.reload.phone_number
    end
  end

  test "a competing claim on the last number leaves the created agent unnumbered" do
    existing = other_owner.start_agent("Existing")
    with_setting(:voipms, :pool, [ FIRST ]) do
      agent = take_first_number_during_lookup(existing) { @owner.start_agent("Scout") }

      assert_equal FIRST, existing.reload.phone_number
      assert_nil agent.phone_number
      assert_nil agent.reload.phone_number
    end
  end

  test "take_number_by_hand leaves call routing untouched when VOIPMS__HAND_ROUTING is unset or blank" do
    assert_nil DurableAssistants.config(:voipms, :hand_routing)
    with_hand_number_env do |agent, forms|
      assert agent.take_number_by_hand("6505550142")

      assert_equal "6505550142", agent.reload.phone_number
      assert_empty forms.select { it["method"] == "setDIDRouting" }
      assert_equal [ "6505550142" ], forms.select { it["method"] == "setSMS" }.map { it["did"] }

      other = User.create!(oidc_sub: "blank-routing", email: "blank@example.test").start_agent("BlankAgent")
      forms.clear
      with_setting(:voipms, :hand_routing, "") do
        assert other.take_number_by_hand("6505550143")
      end

      assert_equal "6505550143", other.reload.phone_number
      assert_empty forms.select { it["method"] == "setDIDRouting" }
    end
  end

  test "take_number_by_hand sets call routing to VOIPMS__HAND_ROUTING when configured" do
    with_hand_number_env do |agent, forms|
      with_setting(:voipms, :hand_routing, "sys:noservice") do
        assert agent.take_number_by_hand("6505550142")
      end

      assert_equal "6505550142", agent.reload.phone_number
      routed = forms.select { it["method"] == "setDIDRouting" }.sole
      assert_equal [ "6505550142", "sys:noservice" ], routed.values_at("did", "routing")
      assert_equal [ "6505550142" ], forms.select { it["method"] == "setSMS" }.map { it["did"] }
    end
  end

  test "take_number_by_hand refuses an invalid VOIPMS__HAND_ROUTING before any HTTP call or assignment" do
    with_hand_number_env do |agent, forms|
      spare = PhoneNumberOrder.create!(number: "6505550142", state: "spare")

      with_setting(:voipms, :hand_routing, "account:100001_agents") do
        assert_raises(DurableAssistants::Voipms::InvalidRouting) { agent.take_number_by_hand("6505550142") }
      end

      assert_empty forms
      assert_nil agent.reload.phone_number
      assert spare.reload.spare?
    end
  end

  test "take_number_by_hand fails loudly without assigning when setDIDRouting returns a voip.ms error" do
    with_hand_number_env(routing_reply: { status: "invalid_did" }) do |agent, forms|
      spare = PhoneNumberOrder.create!(number: "6505550142", state: "spare")

      with_setting(:voipms, :hand_routing, "vm:1234") do
        error = assert_raises(DurableAssistants::Voipms::Error) { agent.take_number_by_hand("6505550142") }
        assert_equal "invalid_did", error.status
      end

      assert_equal [ "setDIDRouting" ], forms.map { it["method"] }
      assert_nil agent.reload.phone_number
      assert spare.reload.spare?
    end
  end

  # Telnyx's spares go first; voip.ms's pool takes over once they are gone,
  # or where the install has none (TELNYX__POOL unset, as in production today).
  test "a new agent takes a Telnyx spare before voip.ms's pool, and voip.ms's once Telnyx's are taken" do
    TelnyxNumber.create!(number: TELNYX_SPARE, messaging_profile_id: "profile-spare")
    with_setting(:telnyx, :pool, [ "+1#{TELNYX_SPARE}" ]) do
      with_setting(:voipms, :pool, [ FIRST ]) do
        forms = stub_voipms
        first = @owner.start_agent("Scout")
        assert_equal TELNYX_SPARE, first.reload.phone_number
        assert_equal DurableAssistants::Telnyx, first.carrier

        assert_equal FIRST, @owner.start_agent("Pip").reload.phone_number
        assert_empty forms, "a pool number needs no voip.ms call either way"
      end
    end
  end

  # A Telnyx number still on the shared messaging profile has no webhook: a text
  # to it, a STOP among them, would reach no one, and the STOP would never follow
  # it to its own profile. bin/rails telnyx:profiles
  # gives it one, and only then may an agent take it, at sign-up or the card.
  test "a Telnyx spare is taken only once it has a messaging profile of its own" do
    TelnyxNumber.create!(number: TELNYX_SPARE, messaging_profile_id: "profile-spare")
    with_setting(:telnyx, :pool, [ TELNYX_UNREADY, TELNYX_SPARE ]) do
      with_setting(:voipms, :pool, [ FIRST ]) do
        assert_equal TELNYX_SPARE, @owner.start_agent("Scout").reload.phone_number
        assert_equal FIRST, @owner.start_agent("Pip").reload.phone_number, "never the number with no profile"

        @owner.approval_phone.destroy!
        card = @owner.start_agent("Card")
        ApprovalPhone.hold(@owner, "6045550199", agent: card, text_consent: true)
        assert_not card.take_spare_number
        assert_nil card.reload.phone_number

        TelnyxNumber.create!(number: TELNYX_UNREADY, messaging_profile_id: "profile-unready")
        assert card.take_spare_number
        assert_equal TELNYX_UNREADY, card.reload.phone_number
        assert_equal DurableAssistants::Telnyx, card.carrier
      end
    end
  end

  test "an agent keeps a Telnyx number it has, and saves, though the number has no profile; it is set anew only with one" do
    with_setting(:telnyx, :pool, [ TELNYX_UNREADY ]) do
      team = other_owner.start_agent("Team")
      assert_not team.update(phone_number: TELNYX_UNREADY)
      assert_equal [ "Phone number isn’t set up for texts yet: it has no Telnyx messaging profile of its own" ], team.errors.full_messages

      team.reload.update_column(:phone_number, TELNYX_UNREADY)
      assert team.reload.update(name: "Team renamed"), "a number it already has is never checked again"
    end
  end

  test "Telnyx spares with their profiles are taken in the pool's order, not the rows'" do
    pool = [ "6475550124", "6475550123", "6475550125" ]
    [ "6475550123", "6475550125", "6475550124" ].each { TelnyxNumber.create!(number: it, messaging_profile_id: "profile-#{it}") }
    with_setting(:telnyx, :pool, pool) do
      assert_equal pool, [ "Scout", "Pip", "Bea" ].map { @owner.start_agent(it).reload.phone_number }
    end
  end

  test "with no Telnyx spares a new agent takes voip.ms's pool, as before" do
    [ [], nil ].each.with_index do |empty, index|
      with_setting(:telnyx, :pool, empty) do
        with_setting(:voipms, :pool, [ [ FIRST, SECOND ][index] ]) do
          agent = @owner.start_agent("Scout #{index}")
          assert_equal [ FIRST, SECOND ][index], agent.reload.phone_number, empty.inspect
          assert_equal DurableAssistants::Voipms, agent.carrier
        end
      end
    end
  end

  test "a Telnyx number given by hand gets no voip.ms routing or SMS callback, and only once it has its own profile" do
    with_hand_number_env do |agent, forms|
      with_setting(:telnyx, :pool, [ TELNYX_SPARE ]) do
        with_setting(:voipms, :hand_routing, "sys:noservice") do
          error = assert_raises(ArgumentError) { agent.take_number_by_hand(TELNYX_SPARE) }
          assert_equal "#{TELNYX_SPARE} has no Telnyx messaging profile of its own yet: run bin/rails telnyx:profiles CONFIRM=yes first", error.message
          assert_nil agent.reload.phone_number

          TelnyxNumber.create!(number: TELNYX_SPARE, messaging_profile_id: "profile-spare")
          assert agent.take_number_by_hand(TELNYX_SPARE)
        end
      end

      assert_equal TELNYX_SPARE, agent.reload.phone_number
      assert_empty forms, "no setDIDRouting or setSMS for a number voip.ms doesn't hold"
    end
  end

  test "with TELNYX__ONLY=true new self-serve agents never take voip.ms pool or DB spares, while existing voip.ms agents stay untouched" do
    existing = other_owner.start_agent("Existing")
    existing.update!(phone_number: FIRST)
    spare = PhoneNumberOrder.create!(number: SECOND, state: "spare")
    TelnyxNumber.create!(number: TELNYX_SPARE, messaging_profile_id: "profile-spare")

    with_setting(:telnyx, :only, true) do
      with_setting(:telnyx, :pool, [ TELNYX_SPARE ]) do
        with_setting(:voipms, :pool, [ "2125550109" ]) do
          first = @owner.start_agent("Scout")
          assert_equal TELNYX_SPARE, first.reload.phone_number
          assert_equal DurableAssistants::Telnyx, first.carrier

          second = @owner.start_agent("Pip")
          assert_nil second.reload.phone_number
          assert_no_enqueued_jobs(only: PhoneNumberOrderJob) { assert_not second.take_spare_number }
          assert_nil second.reload.phone_number
          assert spare.reload.spare?, "DB voip.ms spare is never handed out when TELNYX__ONLY is on"

          assert_equal FIRST, existing.reload.phone_number
          assert_equal DurableAssistants::Voipms, existing.carrier
        end
      end
    end
  end

  private
    def with_hand_number_env(routing_reply: nil)
      install_voipms_settings
      forms = stub_voipms do |form|
        form["method"] == "setDIDRouting" && routing_reply ? routing_reply : { status: "success", sms: 1 }
      end
      with_setting(:voipms, :sms_token, "t" * 32) do
        agent = other_owner.start_agent("HandAgent")
        yield agent, forms
      end
    ensure
      remove_voipms_settings
    end

    def other_owner = User.create!(oidc_sub: "existing", email: "existing@example.com")

    def capture_log
      output = StringIO.new
      previous = Rails.logger
      Rails.logger = ActiveSupport::BroadcastLogger.new(previous, ActiveSupport::Logger.new(output))
      yield
      output.string
    ensure
      Rails.logger = previous
    end

    # SQLite serializes writers. Put a real competing write between the free
    # lookup and the claim to exercise the unique index and retry on SQLite too.
    def take_first_number_during_lookup(existing, &block)
      claimed = false
      take_number = ->(*, payload) do
        if !claimed && payload[:name] == "Agent Exists?" && payload[:sql].include?('"agents"."phone_number"')
          claimed = true
          existing.update_column(:phone_number, FIRST)
        end
      end

      ActiveSupport::Notifications.subscribed(take_number, "sql.active_record", &block)
    end
end
