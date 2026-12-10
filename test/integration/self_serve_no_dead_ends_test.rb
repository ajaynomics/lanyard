require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# The self-serve design hides her assistant's Computer and Permissions from a
# self-serve owner. A link or redirect that used to lead there now leads to
# her assistant's page, never to a page that refuses her.
class SelfServeNoDeadEndsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: test reads the person it signed in
    @agent.workspace.update!(self_serve: true)
  end

  test "her link to connect a computer opens her assistant's page" do
    get connect_link_path("computer", @agent.signed_id(purpose: "connect_computer"))

    assert_redirected_to agent_page_path(@agent)
  end

  test "a send switch locked for the workspace goes back to her assistant's page, saying so" do
    @agent.workspace.update!(asks_every: [ "send_email" ])
    patch agent_path(@agent), params: { agent: { asks_every_email: "0" } }

    assert_redirected_to agent_page_path(@agent)
    assert_match "Ask before every send is set", flash[:alert]
  end
end
