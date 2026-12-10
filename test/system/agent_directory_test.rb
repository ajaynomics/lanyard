require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# The home page's cards in a real browser: one column on a phone, several on a
# desk, and a tap anywhere on a card opens her thread.
class AgentDirectoryTest < ApplicationSystemTestCase
  include AgentTestHelper

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    3.times { |n| @user.start_agent("Assistant #{n}") }
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/[^/]+/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/[^/?]+(\?.*)?\z}).to_return(body: { status: "idle" }.to_json)
  end
  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "the cards stack on a phone, sit side by side on a desk, and open her thread from anywhere on the card" do
    { 390 => 1..1, 1280 => 2.. }.each do |width, columns|
      page.current_window.resize_to(width, 900)
      visit conversations_path
      assert_selector ".agent-card", count: 4

      tops = all(".agent-card").map { it.evaluate_script("this.getBoundingClientRect().top").round }
      assert_includes columns, tops.tally.values.max, "cards in a row at #{width}px"
      assert_equal 0, page.evaluate_script("document.documentElement.scrollWidth - document.documentElement.clientWidth"), "no sideways scroll at #{width}px"
    end

    agent = @user.agents.find_by!(name: "Assistant 1")
    find("##{ActionView::RecordIdentifier.dom_id(agent, :card)}").click
    assert_current_path conversation_path(agent.conversation)
  end

  test "a phone offers Cards and List, and the list's box is closed with no room kept for a toggle" do
    page.current_window.resize_to(390, 844)
    visit conversations_path(lens: "list")
    assert_equal %w[ Cards List ], all(".agent-lenses a").map(&:text)
    assert_no_sideways_scroll

    [ [ "list", 390 ], [ "list", 1280 ], [ "chart", 1280 ] ].each do |lens, width|
      page.current_window.resize_to(width, 900)
      visit conversations_path(lens: lens)
      assert_selector "h1", text: "Your office"
      row, avatar = find(".tree-row", match: :first), find(".tree-row .ui-avatar", match: :first)
      gap = avatar.evaluate_script("this.getBoundingClientRect().left") - row.evaluate_script("this.getBoundingClientRect().left")
      # A list row keeps only its standing's track there; a chart's card keeps its own inset too, but no toggle's 44px.
      assert_operator gap, :<, (lens == "chart" ? 44 : 24), "no empty column left of the avatar in #{lens} at #{width}px"
      assert_no_sideways_scroll
      next if width < 600

      box = find(".agent-group .conversation-list", match: :first)
      assert_equal "1px", box.evaluate_script("getComputedStyle(this).borderBottomWidth"), "the box's bottom edge is drawn in #{lens}"
    end
  end

  private
    def assert_no_sideways_scroll
      assert_equal 0, page.evaluate_script("document.documentElement.scrollWidth - document.documentElement.clientWidth")
    end
end
