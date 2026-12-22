require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# The nearest delivery set wins: the agent's, its workspace's, the workspace
# owner's, then the install's (APP__DELIVERY); with none, nothing changes.
class DeliveryTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup do
    @owner = create_user(name: "Robin")
    @agent = @owner.agents.sole
    @workspace = @agent.workspace
  end

  test "unset everywhere, it is today's: not headless" do
    with_setting(:app, :delivery, nil) do
      assert_nil Delivery.for(@workspace, @agent).mode
      assert_not Delivery.for(@workspace, @agent).headless?
    end
  end

  test "the install's applies where nothing nearer is set" do
    with_setting(:app, :delivery, "headless") { assert Delivery.for(@workspace, @agent).headless? }
  end

  test "the owner's wins over the install's" do
    @owner.update!(delivery: "headless")
    with_setting(:app, :delivery, "other") { assert_equal "headless", Delivery.for(@workspace, @agent).mode }
  end

  test "the workspace's wins over the owner's" do
    @owner.update!(delivery: "other")
    @workspace.update!(delivery: "headless")
    assert_equal "headless", Delivery.for(@workspace, @agent).mode
  end

  test "the agent's wins over the workspace's" do
    @workspace.update!(delivery: "other")
    @agent.update!(delivery: "headless")
    assert_equal "headless", Delivery.for(@workspace, @agent).mode
  end

  # Acn.test goes back to headed. Unset is headed on every install, the sign-up card's too;
  # only a delivery set somewhere makes it headless.
  test "on an install that signs people up on the card, unset is headed; set, headless still applies" do
    with_setting(:app, :sign_up_card, true) do
      [ nil, "" ].each do |unset|
        with_setting(:app, :delivery, unset) do
          assert_nil Delivery.for(@workspace, @agent).mode, unset.inspect
          assert_not Delivery.for(@workspace, @agent).headless?, unset.inspect
        end
      end
      with_setting(:app, :delivery, "headless") { assert Delivery.for(@workspace, @agent).headless? }
    end
  end

  test "a blank setting is unset, so the next one out applies" do
    @agent.update!(delivery: "")
    @workspace.update!(delivery: "headless")
    assert Delivery.for(@workspace, @agent).headless?
  end
end
