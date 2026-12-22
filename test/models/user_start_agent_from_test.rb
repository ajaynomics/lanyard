require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class UserStartAgentFromTest < ActiveSupport::TestCase
  include AgentTestHelper
  include ActiveJob::TestHelper

  self.use_transactional_tests = false

  setup do
    install_sidecar_settings
    @probe = create_user(name: "Fork Probe", email: "fork-probe@example.test")
    @alice = create_user(name: "Fork Alice", email: "fork-alice@example.test")
    @agent = @alice.agents.sole
    @conversation = create_conversation(@agent, durable_id: "12")
    @agent = @conversation.agent
    name_agent(@agent, "Trip planner")
    @agent.update!(instructions: "You are Trip planner. Plan trips.")
    @agent.skills.create!(name: "packing", description: "Make a packing list.", body: "List what to pack.")
    @agent.notes.create!(key: "legacy-only", body: "Do not clone into legacy notes.")
    @agent.memory_lines.remember("passport", "Expires in May.")
    @agent.reload
    @answer = @conversation.messages.create!(entry_key: "5", entry_id: 5, role: "assistant", content: "Porto.")
  end

  teardown do
    User.find_by(id: @alice.id)&.destroy! if @alice # tenancy-ok: non-transactional test cleanup
    User.find_by(id: @probe.id)&.destroy! if @probe # tenancy-ok: non-transactional test cleanup
    remove_sidecar_settings
  end

  test "start_agent_from forks after commit outside any database lock and enqueues setup jobs once forked" do
    probes = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/forks").to_return do
      probes << probe_lock
      { status: 201, body: { id: 40 }.to_json }
    end

    created = nil
    with_campfire_admin do
      with_phone_ordering do
        assert_enqueued_jobs(1, only: CampfireBotJob) do
          assert_enqueued_jobs(1, only: PhoneNumberOrderJob) do
            created = @alice.start_agent_from(@answer, name: "Lisbon guide", request_id: "fork-lock-1")
          end
        end
      end
    end

    assert_equal [ { open_tx: false, sqlite_busy: nil } ], probes
    assert_equal "40", created.conversation.reload.durable_id
    assert_equal [ [ "packing", "Make a packing list.", "List what to pack." ] ], created.skills.pluck(:name, :description, :body)
    assert_equal [ [ "passport", "Expires in May." ] ], created.memory_lines.current.pluck(:key, :body)
    assert_empty created.notes, "start_agent_from must not write to the legacy notes table"
  end

  test "start_agent_from failure raises loudly, leaves no half-made agent, and enqueues no setup jobs" do
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/forks").to_return(status: 503, body: { error: "unavailable" }.to_json)

    with_campfire_admin do
      with_phone_ordering do
        assert_no_enqueued_jobs(only: [ CampfireBotJob, AgentMailboxJob, PhoneNumberOrderJob ]) do
          assert_no_difference [ -> { Agent.count }, -> { Conversation.count }, -> { Skill.count }, -> { Note.count } ] do # tenancy-ok: verifies failed fork leaves nothing behind
            assert_raises(DurableAssistants::PiDurable::Client::Error) do
              @alice.start_agent_from(@answer, name: "Lisbon guide", request_id: "fork-lock-2")
            end
          end
        end
      end
    end
  end

  private
    def with_campfire_admin(&)
      with_setting(:campfire, :url, "http://example-campfire.example.test") do
        with_setting(:campfire, :admin_email, "admin@example.test") do
          with_setting(:campfire, :admin_password, "correct-horse", &)
        end
      end
    end

    def with_phone_ordering(&)
      with_setting(:voipms, :order, true) do
        with_setting(:voipms, :order_cap, 5) do
          with_setting(:voipms, :order_routing, "account:100001_agents") do
            with_setting(:voipms, :order_pop, "16", &)
          end
        end
      end
    end

    def probe_lock
      open_tx = ActiveRecord::Base.connection.transaction_open?
      sqlite_busy = nil
      if ActiveRecord::Base.connection_db_config.adapter == "sqlite3"
        db = SQLite3::Database.new(ActiveRecord::Base.connection_db_config.database)
        db.busy_timeout = 0
        db.execute("BEGIN IMMEDIATE")
        db.execute("UPDATE users SET updated_at = CURRENT_TIMESTAMP WHERE id = ?", [ @probe.id ])
        db.execute("COMMIT")
      end
      { open_tx: open_tx, sqlite_busy: sqlite_busy }
    rescue SQLite3::BusyException => error
      { open_tx: open_tx, sqlite_busy: error.message }
    ensure
      db&.close
    end
end
