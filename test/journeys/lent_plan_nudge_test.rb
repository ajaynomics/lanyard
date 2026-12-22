require "test_helper"
require_relative "../test_helpers/text_journey_helper"

# The lent/Basic plan rule: no usage cutoff, nudge only. Even after heavy
# recorded model spend on the install's lent plan, the workspace is never cut
# off — /agent/accesses stays allowed, texts reach the sidecar, and the agent
# keeps answering — while the owner gets one daily nudge by text to connect
# their own Claude plan or gateway (Agent::BasicPlan.daily).
class LentPlanNudgeJourneyTest < ActionDispatch::IntegrationTest
  include TextJourneyHelper

  setup do
    start_journey(self_serve: true)
    @agent.update_column(:model, Agent::BASIC_MODEL)
    @saved_app = Rails.application.config.x.app.slice(:name, :url)
    Rails.application.config.x.app.merge!(name: "Example", url: "https://app.example.test")
  end

  teardown do
    Rails.application.config.x.app.merge!(@saved_app)
    end_journey
  end

  test "on the lent plan, heavy usage never cuts off replies; the owner gets a daily nudge and the agent keeps answering" do
    assert @agent.reload.basic_plan?
    assert @agent.on_lent_plan?
    assert_nil DurableAssistants.config(:app, :self_serve_monthly_cost_cents), "no default monthly cutoff"

    nudge = Agent::BasicPlan.words(Agent::BasicPlan::NUDGE, @agent.workspace, curly: false)
    assert_includes nudge, "https://app.example.test/workspaces/#{@agent.workspace.id}/credentials"

    # Heavy spend already recorded this month: no cutoff, sidecar access stays allowed.
    record_spend("500")
    assert_not @agent.workspace.over_monthly_ceiling?
    assert_access_allowed

    # First answer of the day arrives with the lent-plan nudge as a separate text.
    asked = owner_texts("What's on Thursday?")
    assert_equal 1, @submissions.size
    assert_includes thread_words.last, "What's on Thursday?"
    run_ends(asked, "Dentist at noon.")
    assert_nil @conversation.reload.failure
    assert_equal [ "Dentist at noon.", nudge ], texts_to_owner

    # More spend the same day: still no cutoff, agent answers cleanly without repeating the nudge.
    record_spend("100")
    assert_access_allowed
    asked_again = owner_texts("And Friday?")
    assert_equal 2, @submissions.size
    run_ends(asked_again, "Lunch at one.")
    assert_nil @conversation.reload.failure
    assert_equal [ "Dentist at noon.", nudge, "Lunch at one." ], texts_to_owner

    # Next day with even more spend: still never cut off, and the daily nudge comes back once.
    travel Agent::BasicPlan::DAY + 1.minute do
      record_spend("100")
      assert_access_allowed
      asked_next_day = owner_texts("And Monday?")
      assert_equal 3, @submissions.size
      run_ends(asked_next_day, "Call at nine.")
      assert_nil @conversation.reload.failure
      assert_equal [ "Dentist at noon.", nudge, "Lunch at one.", "Call at nine.", nudge ], texts_to_owner
    end
  end

  private
    def record_spend(dollars)
      @agent.workspace.model_usages.create!(agent: @agent, agent_name: @agent.name, model: Agent::BASIC_MODEL,
        total_tokens: 1_000_000, cost: BigDecimal(dollars))
    end

    def assert_access_allowed
      post "http://127.0.0.1/agent/accesses",
        params: { actorId: @owner.id.to_s, workspaceId: @agent.id.to_s, gateway: false, model: Agent::BASIC_MODEL },
        headers: rails_bearer, as: :json
      assert_response :ok
      assert_equal true, response.parsed_body["allowed"], "lent plan is never cut off for usage"
    end
end
