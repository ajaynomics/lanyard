require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/concourse_test_helper"

# Campfire and Concourse are off unless the install switches them on
# (APP__CAMPFIRE, APP__CONCOURSE): an install that sets neither has no
# Campfire and no Concourse, even with both set up underneath, as here. Set
# true, each is as it always was. The CRM stays on unless switched off. The
# test environment switches both on (config/app.yml, test:), so these tests
# take the settings away to see the default.
class CampfireConcourseOffByDefaultTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, ConcourseTestHelper, ActiveJob::TestHelper

  CAMPFIRE = "http://example-campfire".freeze

  setup { install_sidecar_settings }
  teardown { remove_sidecar_settings }

  test "an install that sets neither has no Campfire and no Concourse, and keeps its CRM" do
    production = with_env("APP__CAMPFIRE" => nil, "APP__CONCOURSE" => nil, "APP__CRM" => nil) { Rails.application.config_for(:app, env: "production") }

    assert_equal false, production[:campfire]
    assert_equal false, production[:concourse]
    assert_equal true, production[:crm]
  end

  test "an install that sets them true has Campfire and Concourse" do
    production = with_env("APP__CAMPFIRE" => "true", "APP__CONCOURSE" => "true") { Rails.application.config_for(:app, env: "production") }

    assert_equal true, production[:campfire]
    assert_equal true, production[:concourse]
  end

  test "unset, a new person's agent gets no Campfire bot, and no Campfire or Concourse shows, joins or gives tools" do
    campfire_set_up do
      unset do
        assert_no_enqueued_jobs(only: CampfireBotJob) { sign_in_via_ajent }
        agent = signed_in.starter
        create_concourse_agent(agent)
        assert_nil agent.reload.campfire_bot

        get agent_channels_path(agent)
        assert_response :success
        assert_select "#campfire", count: 0
        assert_select "#concourse", count: 0
        assert_no_match(/Campfire|Concourse/, css_select(".settings__pane").text)
        get workspace_path(shared_workspace)
        assert_select "#campfire", count: 0
        assert_select "#concourse_network", count: 0
        assert_empty agent.reload.own_tools.map(&:tool_name).grep(/campfire|concourse/)
        get agent_permissions_path(agent)
        assert_no_match(/Campfire|Concourse/, css_select(".settings__pane").text)

        get new_agent_concourse_join_path(agent)
        assert_response :not_found
        post agent_concourse_join_path(agent)
        assert_response :not_found
      end
    end
  end

  test "set true, a new person's agent gets its Campfire bot, and Campfire and Concourse show and give tools as always" do
    campfire_set_up do
      with_setting(:app, :campfire, true) do
        with_setting(:app, :concourse, true) do
          assert_enqueued_jobs(1, only: CampfireBotJob) { sign_in_via_ajent }
          agent = signed_in.starter
          create_concourse_agent(agent)
          agent.create_campfire_bot!(bot_key: "4-abc123")

          get agent_channels_path(agent)
          assert_select "#campfire", text: /Campfire/
          assert_select "#concourse", text: /Concourse/
          get workspace_path(shared_workspace)
          assert_select "#campfire"
          assert_select "#concourse_network"
          tools = agent.reload.own_tools.map(&:tool_name)
          assert_includes tools, "campfire_say"
          assert_includes tools, "concourse_send"
          get agent_permissions_path(agent)
          assert_match "Ask before every Concourse send", response.body

          get new_agent_concourse_join_path(agent)
          assert_response :success
        end
      end
    end
  end

  private
    def signed_in = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in

    # A workspace they share, whose page has the Campfire and Concourse sections.
    def shared_workspace
      Workspace.create!(name: "Pilot").tap { it.memberships.create!(user: signed_in, role: "owner") }
    end

    # Neither switch set at all: nil, as the reader sees an install's missing key.
    def unset(&block)
      with_setting(:app, :campfire, nil) do
        with_setting(:app, :concourse, nil, &block)
      end
    end

    # The install's Campfire, with an administrator to make bots as. Concourse is set up in tests (config/concourse.yml).
    def campfire_set_up(&block)
      with_setting(:campfire, :url, CAMPFIRE) do
        with_setting(:campfire, :admin_email, "admin@example.com") do
          with_setting(:campfire, :admin_password, "secret", &block)
        end
      end
    end

    def with_env(variables)
      previous = ENV.slice(*variables.keys)
      variables.each { |key, value| ENV[key] = value }
      Rails.app.creds.reload
      yield
    ensure
      variables.each_key { |key| ENV[key] = previous[key] }
      Rails.app.creds.reload
    end
end
