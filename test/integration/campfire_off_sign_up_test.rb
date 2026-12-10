require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# An install with Campfire switched off (APP__CAMPFIRE) makes no Campfire for
# someone new: their first agent asks Campfire for no bot and holds no room,
# and its channels page says nothing of Campfire, even where the install's
# Campfire and its administrator are set, as here.
class CampfireOffSignUpTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  CAMPFIRE = "http://example-campfire".freeze
  EMAIL = "marco@example.com".freeze

  setup do
    install_sidecar_settings
    install_voipms_settings
    stub_voipms
  end
  teardown do
    remove_voipms_settings
    remove_sidecar_settings
  end

  test "on, a new person's first agent asks Campfire for its bot" do
    campfire_set_up do
      assert_enqueued_jobs 1, only: CampfireBotJob do
        listed { sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example") }
      end
    end
  end

  test "off, someone signing up on the card gets an agent with no Campfire bot, no room and no Campfire on its channels" do
    campfire_set_up do
      with_setting(:app, :campfire, false) do
        card_on do
          assert_no_enqueued_jobs(only: CampfireBotJob) do
            sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
            patch sign_up_path, params: { sign_up: { name: "Marco Example", email: EMAIL, number: "6045550199", address: "12 Main Street",
              emergency_notice: "1", terms: "1" } }
            assert_redirected_to root_path
            follow_redirect!
          end
          assert_response :success

          assert_no_campfire_for signed_in.starter
        end
      end
    end
  end

  test "off, someone the install lists signs up with no Campfire bot, no room and no Campfire on their agent's channels" do
    campfire_set_up do
      with_setting(:app, :campfire, false) do
        listed do
          assert_no_enqueued_jobs(only: CampfireBotJob) do
            sign_in_via_ajent(subject: "77", email: EMAIL, name: "Marco Example")
            claim_username("marco")
          end

          assert_no_campfire_for signed_in.starter
        end
      end
    end
  end

  private
    def signed_in = User.find_by!(oidc_sub: "77") # tenancy-ok: the test reads the person it signed in

    def assert_no_campfire_for(agent)
      assert agent, "they have their first agent"
      assert_nil agent.reload.campfire_bot
      assert_equal 0, CampfireBot.count, "no Campfire bot anywhere" # tenancy-ok: the test counts every bot
      assert_equal 0, Workspace::CampfireRoom.count, "no Campfire room anywhere" # tenancy-ok: the test counts every room

      get agent_section_path(agent, :channels)
      assert_response :success
      assert_select "#campfire", count: 0
      assert_no_match "Campfire", css_select(".settings__pane").text
    end

    # The install's Campfire, with an administrator to make bots as.
    def campfire_set_up(&block)
      with_setting(:campfire, :url, CAMPFIRE) do
        with_setting(:campfire, :admin_email, "admin@example.com") do
          with_setting(:campfire, :admin_password, "secret", &block)
        end
      end
    end

    def listed(&block)
      with_setting(:mail, :domain, "agents.example.com") do
        with_setting(:mail, :smtp_address, "smtp.example.com", &block)
      end
    end

    def card_on(&block)
      with_setting(:app, :sign_up_card, true) do
        with_setting(:voipms, :order, true) do
          with_setting(:voipms, :order_cap, 5) do
            with_setting(:voipms, :order_routing, "account:100001_agents") do
              with_setting(:voipms, :order_pop, "16", &block)
            end
          end
        end
      end
    end
end
