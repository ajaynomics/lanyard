require "test_helper"

class Agent::PhonePoolTest < ActiveSupport::TestCase
  FIRST = "2125550100"
  SECOND = "2125550101"

  setup do
    @owner = User.create!(oidc_sub: "self-serve", email: "scout@example.com")
    @workspace = @owner.personal_workspace
    @workspace.update!(self_serve: true)
  end

  test "the first self-serve agent has an address only where the install has mail" do
    with_setting(:mail, :domain, "agents.example") do
      with_setting(:mail, :smtp_address, nil) do
        @owner.start_starter
        agent = @workspace.agents.sole
        assert_nil agent.email_address

        with_setting(:mail, :smtp_address, "smtp.agents.example") do
          assert_equal "assistant@agents.example", agent.email_address
        end
      end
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

  private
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
