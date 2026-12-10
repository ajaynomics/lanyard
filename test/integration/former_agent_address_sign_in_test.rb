require "test_helper"
require_relative "../test_helpers/fake_ajent"
require_relative "../test_helpers/stored_agent_test_helper"

class FormerAgentAddressSignInTest < ActionDispatch::IntegrationTest
  include FakeAjentTestHelper
  include StoredAgentTestHelper

  setup do
    @test_mode = OmniAuth.config.test_mode
    OmniAuth.config.test_mode = false
  end
  teardown { OmniAuth.config.test_mode = @test_mode }

  test "the real callback signs in without reusing a starter's former address" do
    owner = User.create!(oidc_sub: "previous-owner", email: "previous@example.com")
    agent = stored_agent(owner, name: "Scout", email_name: "scout", former_email_names: [ "assistant" ])
    assert_equal [ "assistant" ], agent.former_email_names

    sign_in_through FakeAjent.new
    assert_redirected_to edit_username_path
    follow_redirect! while response.redirect?
    assert_response :success

    person = User.find_by!(oidc_sub: "sub-maya") # tenancy-ok: the person who just signed in
    assert_not_equal "assistant", person.agents.sole.email_name
    assert_equal "scout", agent.reload.email_name
    assert_equal [ "assistant" ], agent.former_email_names
  end
end
