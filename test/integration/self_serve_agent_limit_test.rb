require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# A self-serve install capped at one agent (APP__SELF_SERVE_AGENT_LIMIT=1): the
# starter sign-up makes is the free one, made with no refusal. Another is
# refused on a page that says how to get one, and orders nothing. An admin has
# no limit; the test install's operator is one, so the rest run as no admin.
class SelfServeAgentLimitTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, ActiveJob::TestHelper

  setup { install_sidecar_settings }
  teardown { remove_sidecar_settings }

  test "at a limit of one, sign-up still makes the starter, with no refusal" do
    limited_to_one do
      no_admins { sign_in_via_ajent(ordinary: false) }
    end

    person = User.find_by!(oidc_sub: "42") # tenancy-ok: the person the test signed up
    assert person.personal_workspace.self_serve?
    assert_equal 1, person.made_agents.count
  end

  test "a second agent is refused on a page that says how to get one, and orders no number" do
    sign_in_via_ajent(ordinary: false)
    claim_username

    limited_to_one do
      no_admins do
        ordering_on do
          assert_no_difference -> { Agent.count } do # tenancy-ok: none made anywhere
            assert_no_enqueued_jobs(only: PhoneNumberOrderJob) do
              post agents_path, params: { agent: { name: "One too many" } }
            end
          end
        end
      end
    end

    assert_response :forbidden
    assert_select "h1", "One assistant per office, for now."
    assert_select "p", I18n.t("agents.limit.line", address: "support@example.com")
    assert_select "a.button[href=?]", "mailto:support@example.com?subject=Another%20assistant", text: I18n.t("agents.limit.button")
  end

  test "the refusal page gives the install's support address" do
    sign_in_via_ajent(ordinary: false)
    claim_username

    limited_to_one do
      no_admins { with_setting(:app, :support_address, "help@office.example") { post agents_path, params: { agent: { name: "One too many" } } } }
    end

    assert_select "p", "Want another? Write to help@office.example and we’ll sort it out."
    assert_select "a.button[href=?]", "mailto:help@office.example?subject=Another%20assistant"
  end

  test "an admin has no limit" do
    sign_in_via_ajent(ordinary: false)
    person = User.find_by!(oidc_sub: "42") # tenancy-ok: the person the test signed up

    limited_to_one do
      assert_difference -> { person.made_agents.count } do
        person.start_agent("Another")
      end
      with_setting(:access, :admins, []) do
        assert_raises(ActiveRecord::RecordInvalid) { person.start_agent("Not as a person") }
      end
    end
  end

  private
    def limited_to_one(&block) = with_setting(:app, :self_serve_agent_limit, 1, &block)
    def no_admins(&block) = with_setting(:access, :admins, [], &block)

    def ordering_on(&block)
      with_setting(:voipms, :order, true) do
        with_setting(:voipms, :order_cap, 5) do
          with_setting(:voipms, :order_routing, "account:100001_agents") do
            with_setting(:voipms, :order_pop, "16", &block)
          end
        end
      end
    end
end
