require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Each of an agent's settings sections is under its own page's address, /maya/agents/ada/tools, as that page is
# (config/routes.rb); an old link, by its id, is sent there for good.
class AgentSettingsAddressesTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  SECTIONS = %w[ instructions tools skills prompts routines permissions credentials helpers computer channels tasks ].freeze

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: test reads the person it signed in
  end
  teardown { remove_sidecar_settings }

  test "each settings section answers at its agent's address, and its old address sends there for good" do
    @agent.user.update!(username: "maya")
    address = "/maya/agents/#{@agent.handle}"

    SECTIONS.each do |section|
      get "#{address}/#{section}"
      assert_response :success, section

      get "/agents/#{@agent.id}/#{section}"
      assert_response :moved_permanently, section
      assert_redirected_to "#{address}/#{section}", section
    end
  end

  test "the settings sidebar links each section at its agent's address" do
    @agent.user.update!(username: "maya")
    address = "/maya/agents/#{@agent.handle}"

    get "#{address}/tools"
    %w[ instructions tools skills prompts routines permissions credentials ].each do |section|
      assert_select "a[href=?]", "#{address}/#{section}", { minimum: 1 }, section
    end
    assert_select "a[aria-current=page][href=?]", "#{address}/tools"
  end

  test "before its person has a username, its sections stay at its id" do
    assert_nil @agent.user.username
    SECTIONS.each do |section|
      get "/agents/#{@agent.id}/#{section}"
      assert_response :success, section
    end
  end

  test "a section at another person's username, or of an agent outside their workspaces, is not found" do
    @agent.user.update!(username: "maya")
    get "/sam/agents/#{@agent.handle}/tools"
    assert_response :not_found
    get "/maya/agents/nobody/tools"
    assert_response :not_found
  end

  test "an old address of an agent the person can't see is not found, as one that never was, and sends nowhere" do
    other = User.create!(oidc_sub: "other", email: "jo@elsewhere.test", username: "jo") # tenancy-ok: another person, for the test
    theirs = other.start_agent("Robin")
    missing = Agent.maximum(:id).to_i + 1

    [ theirs.id, missing ].each do |id|
      [ "", *SECTIONS.map { "/#{it}" } ].each do |section|
        get "/agents/#{id}#{section}"
        assert_response :not_found, "#{id}#{section}"
        assert_nil response.location, "#{id}#{section}"
      end
    end
    get "/jo/agents/#{theirs.handle}/permissions"
    assert_response :not_found
  end

  test "a saved section sends the person back to it at its agent's address" do
    @agent.user.update!(username: "maya")

    patch "/agents/#{@agent.id}/instructions", params: { agent: { instructions: "Be brief." } }
    assert_redirected_to "/maya/agents/#{@agent.handle}/instructions"
  end
end
