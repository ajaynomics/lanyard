require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# The live case on a live install, 7 Dec 2026: her owner texted "show me
# your screen" and Jane sent a screenshot. Her screen link was 222
# characters (https://x.test/screen_links/ and a signed id), too long to
# text whole. Now it is a bare short link, of at most 70 characters, that
# still opens only for its owner, signed in, for ten minutes.
class Tool::ScreenLinkTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup do
    @owner = create_user(name: "Alice")
    @agent = @owner.agents.sole
    @agent.create_computer!(provider: "sprites", state: "on")
    @conversation = @agent.conversation
  end

  test "the link is bare and at most 70 characters on a short host, even for a thread and owner numbered in the millions" do
    with_setting(:app, :url, "https://x.test") do
      link = Tool::ScreenLink.new(Struct.new(:conversation, :agent, :user).new(@conversation, @agent, @owner)).call.fetch(:link)
      assert_match %r{\Ax\.test/s/[0-9A-Za-z-]+\z}, link
      assert_operator link.length, :<=, 70, link
    end
    large = "x.test/s/#{Tool::ScreenLink.token(Conversation.new(id: 99_999_999), User.new(id: 99_999_999))}"
    assert_operator large.length, :<=, 70, large
  end

  test "the token names its thread for its owner for ten minutes, and nothing for anyone else, later, or changed" do
    token = Tool::ScreenLink.token(@conversation, @owner)
    assert_equal @conversation.id, Tool::ScreenLink.conversation_id(token, @owner)
    assert_nil Tool::ScreenLink.conversation_id(token, create_user(name: "Mallory"))
    assert_nil Tool::ScreenLink.conversation_id(token.sub(/\A\w+/) { (it.to_i(36) + 1).to_s(36) }, @owner), "another thread's id"
    assert_nil Tool::ScreenLink.conversation_id(token.sub(/.\z/) { it == "a" ? "b" : "a" }, @owner)
    assert_nil Tool::ScreenLink.conversation_id("#{token}x", @owner)
    assert_nil Tool::ScreenLink.conversation_id(nil, @owner)
    travel Tool::ScreenLink::LASTS + 1.second
    assert_nil Tool::ScreenLink.conversation_id(token, @owner)
  end

  test "its description and her standing instructions send the link, not a screenshot, when the owner asks to see her screen" do
    assert_match "send them this link, not a screenshot", Tool::ScreenLink.declaration[:description]
    assert_match "When the person who owns you asks to see or watch your screen, send them the link from screen_link, not a screenshot.",
      @agent.reload.definition([])[:instructions]
    @agent.computer.update!(state: "off")
    assert_no_match "screen_link", @agent.reload.definition([])[:instructions], "said only where the screen is there to show"
  end
end
