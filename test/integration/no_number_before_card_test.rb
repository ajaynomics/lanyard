require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# A phone number costs money and can't be given back, so a self-serve agent
# gets one only once its person has signed the card with a mobile given
# (Agent#ready_for_number?): not at sign-in, not when the starter is made,
# not on a skipped mobile. The sweep and every order job check again when
# they run, so a job queued before this rule buys nothing either.
# (Agent 22 on a live install, 8 Dec 2026: the sweep ordered for a starter whose
# person had saved nothing, eight minutes after sign-in.)
class NoNumberBeforeCardTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  EMAIL = "nobody@example.com"

  setup do
    install_sidecar_settings
    install_voipms_settings
    @texts = stub_voipms
  end
  teardown do
    remove_voipms_settings
    remove_sidecar_settings
  end

  test "signing in orders nothing and hands out no spare, and the sweep and a queued job order nothing either" do
    card_on do
      spare = PhoneNumberOrder.create!(number: "4165550100", state: "spare")
      assert_no_enqueued_jobs(only: PhoneNumberOrderJob) { sign_in_new }
      starter = signed_in.starter

      sweep_and_order(starter)

      assert_nothing_bought
      assert_empty PhoneNumberOrder.where.not(agent_id: nil)
      assert_nil starter.reload.phone_number
      assert_equal [ nil, "spare" ], spare.reload.slice(:agent_id, :state).values
    end
  end

  test "a sweep tick with an unsigned starter queues nothing" do
    card_on do
      sign_in_new
      clear_enqueued_jobs

      assert_no_enqueued_jobs(only: PhoneNumberOrderJob) { PhoneNumberSweepJob.perform_now }
    end
  end

  test "a person made at sign-in, by any door the provider offers, is ordered nothing" do
    card_on do
      person = nil
      assert_no_enqueued_jobs(only: PhoneNumberOrderJob) { person = User.sign_in!(sub: "google-oauth2|5", email: EMAIL, name: "Pat Example") }
      assert person.personal_workspace.self_serve?
      sweep_and_order(person.starter)

      assert_nothing_bought
    end
  end

  test "the card sent with a cell outside the US and Canada is refused and orders nothing, then or on a later sweep" do
    card_on do
      sign_in_new
      starter = signed_in.starter
      patch sign_up_path, params: card(number: "+44 20 7946 0958")
      assert_response :unprocessable_entity
      assert_nil signed_in.terms_accepted_at

      sweep_and_order(starter)
      assert_nothing_bought
    end
  end

  test "a skipped mobile orders nothing, then or on a later sweep" do
    ordering_on do
      sign_in_new
      patch username_path, params: { user: { username: "pat" }, agent: { name: "Robin" } }
      starter = signed_in.starter

      assert_no_enqueued_jobs(only: PhoneNumberOrderJob) { patch mobile_path, params: { skip: 1 } }
      sweep_and_order(starter)
      assert_nothing_bought
    end
  end

  test "the card signed with a mobile given orders her number once, and the sweep asks for it again only then" do
    card_on do
      sign_in_new
      starter = signed_in.starter

      patch sign_up_path, params: card(number: "(604) 555-0199")
      assert_equal [ [ starter, { "country" => "CA", "region" => "BC", "area_code" => "604" } ] ], orders_queued_for_agents,
        "one order for her number; the pool's spare refill aside"

      clear_enqueued_jobs
      PhoneNumberSweepJob.perform_now
      assert_equal [ [ starter, nil ] ], orders_queued_for_agents
    end
  end

  test "signing in leaves the pool's number free; signing the card takes it and texts the code from it" do
    card_on do
      with_setting(:voipms, :pool, [ "2125550100" ]) do
        sign_in_new
        starter = signed_in.starter
        assert_nil starter.reload.phone_number, "nothing held for a sign-in alone"

        perform_enqueued_jobs { patch sign_up_path, params: card(number: "(604) 555-0199") }

        assert_equal "2125550100", starter.reload.phone_number
        assert_equal [ [ "2125550100", "6045550199" ] ], @texts.select { it["method"] == "sendSMS" }.map { it.values_at("did", "dst") }.uniq
        assert_nothing_bought
      end
    end
  end

  test "a signed-up owner's second agent takes the pool's number as it is made, and nothing is bought" do
    card_on do
      signed_up
      with_setting(:voipms, :pool, [ "2125550100" ]) do
        second = nil
        assert_no_enqueued_jobs(only: PhoneNumberOrderJob) { second = signed_in.start_agent("Second") }
        assert_equal "2125550100", second.reload.phone_number
        assert_nothing_bought
      end
    end
  end

  test "the card signed with a mobile given takes the spare at once, once" do
    card_on do
      spare = PhoneNumberOrder.create!(number: "4165550100", state: "spare")
      sign_in_new
      starter = signed_in.starter

      patch sign_up_path, params: card(number: "(604) 555-0199")
      assert_equal [ starter.id, "ordered" ], spare.reload.slice(:agent_id, :state).values
      assert_equal "4165550100", starter.reload.phone_number
      assert_no_enqueued_jobs(only: PhoneNumberOrderJob) { PhoneNumberSweepJob.perform_now }
    end
  end

  test "an agent that has its number buys none when a job for it runs again" do
    card_on do
      starter = signed_up
      starter.update_column(:phone_number, "4165550100")

      PhoneNumberOrderJob.perform_now(starter, nil)
      assert_nothing_bought
    end
  end

  test "an order that timed out, still unknown, is never bought again by a later job" do
    card_on do
      starter = signed_up
      PhoneNumberOrder.create!(agent: starter, number: "6045550100", state: "unknown")

      PhoneNumberOrderJob.perform_now(starter, nil)
      assert_nothing_bought
      assert_equal 1, PhoneNumberOrder.where(agent: starter).count
    end
  end

  private
    # The sweep's tick, then any order job it queued, and one queued for the
    # starter before this rule, run.
    def sweep_and_order(starter)
      PhoneNumberSweepJob.perform_now
      perform_enqueued_jobs(only: PhoneNumberOrderJob)
      PhoneNumberOrderJob.perform_now(starter, nil)
    end

    def assert_nothing_bought
      assert_empty @texts.map { it["method"] }.grep(/DID|RateCenter/), "no number looked for or bought"
    end

    # Order jobs queued for an agent, as [agent, place]; the spare refill (no agent) aside.
    def orders_queued_for_agents
      enqueued_jobs.select { it["job_class"] == "PhoneNumberOrderJob" }.map { it["arguments"] }
        .reject { it.first.nil? }
        .map { |agent, place| [ GlobalID::Locator.locate(agent["_aj_globalid"]), place&.except("_aj_symbol_keys", "_aj_ruby2_keywords") ] }
    end

    def signed_up
      sign_in_new
      patch sign_up_path, params: card(number: "(604) 555-0199")
      clear_enqueued_jobs
      signed_in.starter.reload
    end

    # Someone new, on open sign-up as a live install is, so their workspace is
    # self-serve from the start (User.create_signed_in).
    def sign_in_new
      sign_in_via_ajent(subject: "77", email: EMAIL, name: "Pat Example", ordinary: false)
      assert signed_in.personal_workspace.self_serve?
    end

    def signed_in = User.find_by!(oidc_sub: "77") # tenancy-ok: the test reads the person it signed in

    def card(**fields)
      { sign_up: { name: "Pat Example", email: EMAIL, number: "6045550199", emergency_notice: "1", terms: "1" }.merge(fields) }
    end

    def card_on(&block)
      with_setting(:app, :sign_up_card, true) { ordering_on(&block) }
    end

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
