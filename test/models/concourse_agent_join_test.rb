require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/concourse_test_helper"

class ConcourseAgentJoinTest < ActiveSupport::TestCase
  include AgentTestHelper
  include ConcourseTestHelper

  self.use_transactional_tests = false

  setup do
    @cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    @probe = create_user(name: "Join Probe", email: "join-probe@example.test")
    @alice = create_user(name: "Join Alice", email: "join-alice@example.test")
    @agent = @alice.agents.sole
    @concourse = stub_fake_concourse
  end

  teardown do
    if @agent && (reloaded = Agent.find_by(id: @agent.id)) # tenancy-ok: non-transactional test cleanup
      reloaded.destroy!
    end
    User.find_by(id: @alice.id)&.destroy! if @alice # tenancy-ok: non-transactional test cleanup
    User.find_by(id: @probe.id)&.destroy! if @probe # tenancy-ok: non-transactional test cleanup
    Rails.cache = @cache if @cache
  end

  test "replacing a declined Concourse identity retires the old credential after commit outside any database lock" do
    first = join_and_decline
    old_client_id = first.client_id

    join = ConcourseAgent::Join.start(@agent)
    code = authorization_code_for(join)
    probes = []
    stub_request(:post, "#{ORIGIN}/connect/revoke").to_return do
      probes << probe_lock
      { status: 204 }
    end

    updated = join.finish(@agent, code, joiner: @alice)

    assert_equal [ { open_tx: false, sqlite_busy: nil } ], probes
    assert_equal first.id, updated.id
    assert_not_equal old_client_id, updated.reload.client_id
    assert_nil updated.cursor
    assert_nil updated.push_token
  end

  test "a retire failure after replacing a declined Concourse identity raises loudly while leaving the new row consistent" do
    first = join_and_decline
    old_client_id = first.client_id
    first.update!(cursor: "cur-1", push_token: "push-1", check_error: "old error", checked_at: 1.hour.ago)

    join = ConcourseAgent::Join.start(@agent)
    code = authorization_code_for(join)
    stub_request(:post, "#{ORIGIN}/connect/revoke").to_return(status: 503, body: { error: "unavailable" }.to_json)

    error = assert_raises(DurableAssistants::Concourse::Client::Error) { join.finish(@agent, code, joiner: @alice) }

    assert_includes error.message, "could not be retired on Concourse"
    assert_not_equal old_client_id, first.reload.client_id
    assert_equal "awaiting_approval", first.status
    assert_nil first.cursor
    assert_nil first.push_token
    assert_nil first.checked_at
    assert_nil first.check_error
  end

  private
    def join_and_decline
      join = ConcourseAgent::Join.start(@agent)
      code = authorization_code_for(join)
      identity = join.finish(@agent, code, joiner: @alice)
      @concourse.decline!
      identity.update!(status: "declined")
      identity
    end

    def authorization_code_for(join)
      URI.decode_www_form(URI(Net::HTTP.get_response(URI(join.url(@agent)))["location"]).query).to_h.fetch("code")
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
