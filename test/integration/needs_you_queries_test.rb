require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/query_count_helper"

class NeedsYouQueriesTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include QueryCountHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @person = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the person it signed in
    @conversation = create_conversation(@person.agents.sole)
  end

  teardown { remove_sidecar_settings }

  test "each chat request reads waiting cards once for both the badge and the sidebar" do
    card = waiting_card
    stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: hash_including({}))
      .to_return(body: { status: "waiting", pendingInputs: [] }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [], more: false }.to_json)

    assert_one_waiting_query_on_chat
    assert_select "#app_badge[data-badge-count-value='1']"
    assert_select ".chat-sidebar .agent-group__waiting", text: "1 waiting"

    travel_to card.expires_at + 1.minute do
      assert_one_waiting_query_on_chat
      assert_select "#app_badge[data-badge-count-value='0']"
      assert_select ".chat-sidebar .agent-group__waiting", count: 0
    end
  end

  test "two reads of Current.needs_you in one request run the query once" do
    card = waiting_card
    single = Current.set(user: @person, needs_you: nil) do
      queries_in { assert_equal [ card ], Current.user.needs_you.to_a }
    end
    assert_operator single, :>=, 1

    Current.set(user: @person, needs_you: nil) do
      assert_nil Current.needs_you
      ActiveRecord::Base.clear_query_caches_for_current_thread
      assert_queries_count(single) do
        assert_equal [ card ], Current.user.needs_you.to_a
        ActiveRecord::Base.clear_query_caches_for_current_thread
        assert_equal [ card ], Current.user.needs_you.to_a
      end
      assert_equal [ card ], Current.needs_you.to_a
    end
  end

  private
    def waiting_card
      @conversation.invocations.create!(task_id: "7", call_id: "waiting", tool_name: "ask_person",
        arguments: { "question" => "Which day?" }, digest: "d", state: :awaiting_person, expires_at: 1.hour.from_now)
    end

    def assert_one_waiting_query_on_chat
      queries = waiting_queries { get conversation_path(@conversation) }

      assert_response :ok
      assert_equal 1, queries.size, "Badge and sidebar should share the same workspace-wide waiting cards"
    end

    def waiting_queries
      queries = []
      record = ->(*, payload) do
        sql = payload[:sql]
        if sql.match?(/\ASELECT "invocations"\.\* FROM "invocations".*"workspace_memberships".*"invocations"\."state".*"invocations"\."expires_at"/)
          queries << [ sql, payload[:binds] ]
        end
      end
      ActiveSupport::Notifications.subscribed(record, "sql.active_record") { yield }
      queries
    end
end
