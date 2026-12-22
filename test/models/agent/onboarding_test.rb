require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# What an owner has still to set up, read from state kept elsewhere: nothing of its own.
class Agent::OnboardingTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup do
    @owner = create_user(name: "Robin")
    @agent = @owner.agents.sole
  end

  test "a new owner has every step to do: her cell, her welcome, and Google" do
    assert_equal %i[ phone welcomed google ], onboarding.missing
  end

  test "each step is done by the state that already says so, and all of them make it complete" do
    ApprovalPhone.create!(user: @owner, agent: @agent, number: "6045550199", confirmed_at: Time.current)
    assert_not_includes onboarding.missing, :phone

    @owner.update!(welcome_emailed_at: Time.current)
    assert_not_includes onboarding.missing, :welcomed

    @agent.workspace.mcp_servers.create!(user: @owner, name: "calendar", **McpServer.gallery_attributes(:calendar),
      oauth_tokens: { "access_token" => "synthetic-access" })
    assert_not_includes onboarding.missing, :google

    assert_empty onboarding.missing, "the morning brief and evening wrap are offers, not steps: neither is needed"
  end

  test "an unconfirmed cell and a Google connector never signed in count for nothing" do
    ApprovalPhone.create!(user: @owner, agent: @agent, number: "6045550199", code: "123456", code_sent_at: Time.current)
    @agent.workspace.mcp_servers.create!(user: @owner, name: "calendar", **McpServer.gallery_attributes(:calendar))

    assert_includes onboarding.missing, :phone
    assert_includes onboarding.missing, :google
  end

  private
    def onboarding = Agent::Onboarding.new(@agent.reload)
end
