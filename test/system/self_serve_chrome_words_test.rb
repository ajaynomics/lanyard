require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# A self-serve owner's signed-in chrome (the header, the settings sidebar, the
# conversation's sidebar and bar) at a laptop's width and a phone's says
# "assistant", never "agent": the self-serve words. A workspace that isn't
# self-serve keeps its own words.
class SelfServeChromeWordsTest < ApplicationSystemTestCase
  include AgentTestHelper

  WIDTHS = [ [ 1280, 900 ], [ 390, 844 ] ].freeze
  # The chrome, not a page's own content: its header, its sidebars and their bars.
  CHROME = ".app-header, .settings__nav, .chat-sidebar, .chat__header, .chat-panel".freeze
  # Words self-serve copy never uses (docs/design.md), watched here and listed, not yet asserted beyond agent.
  OTHERS = /\b(AI|workflows?|trial|apps?|threads?|connectors?|tools?)\b/i

  setup do
    install_sidecar_settings
    stub_request(:get, %r{#{SIDECAR}/v1/}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the signed-in person
    @conversation = create_conversation(@agent)
  end

  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "a self-serve owner's chrome says assistant, never agent, at 1280 and 390" do
    @agent.workspace.update!(self_serve: true)

    # The test install's operator is an admin; a self-serve owner isn't, and her Models page is her workspace's.
    with_setting(:access, :admins, []) { walk }
    found = walk.select { |_, _, text| text.match?(/\bagents?\b/i) }
    others = walk.flat_map { |width, path, text| text.scan(OTHERS).flatten.map { "#{width} #{path}: #{it}" } }.uniq
    puts "Other self-serve words in the chrome:\n#{others.join("\n")}" if others.any?
    assert_empty found.map { |width, path, text| "#{width} #{path}: #{text[/.{0,40}\bagents?\b.{0,40}/im]}" }
  end

  # What a screen reader or a hover says in her conversation's sidebar, in the approved words.
  test "a self-serve owner's sidebar search is labelled with her assistant's name" do
    on_her_conversation
    assert_selector "label[for=sidebar_search]", text: "Search your messages with #{@agent.name}", visible: :all
  end

  test "a self-serve owner's new-assistant button says New assistant" do
    on_her_conversation
    assert_selector ".chat-sidebar__new[aria-label='New assistant'][title='New assistant (⌘N)']"
  end

  test "a self-serve owner's sidebar and its panel are named Your assistant" do
    on_her_conversation
    assert_selector "nav.chat-sidebar[aria-label='Your assistant']", visible: :all
    assert_selector "dialog.chat-panel[aria-label='Your assistant']", visible: :all
  end

  test "a workspace that isn't self-serve keeps its agent words" do
    page.current_window.resize_to(1280, 900)
    visit settings_account_path
    within(".settings__nav") { assert_link "‹ Agents" }
    visit conversation_path(@conversation)
    assert_selector "label[for=sidebar_search]", text: "Search this agent’s messages", visible: :all
    assert_selector ".chat-sidebar__new[aria-label='New agent'][title='New agent (⌘N)']"
    assert_selector "nav.chat-sidebar[aria-label='Agents']", visible: :all
    assert_selector "dialog.chat-panel[aria-label='Agents']", visible: :all
  end

  private
    def on_her_conversation
      @agent.workspace.update!(self_serve: true)
      page.current_window.resize_to(1280, 900)
      visit conversation_path(@conversation)
    end

    # Each page, at each width: [width, path, the chrome's visible words].
    def walk
      @walk ||= WIDTHS.flat_map do |width, height|
        page.current_window.resize_to(width, height)
        pages.map do |path|
          visit path
          [ width, path, page.evaluate_script(<<~JS, CHROME) ]
            Array.from(document.querySelectorAll(arguments[0])).filter(element => element.checkVisibility())
              .map(element => element.innerText).join("\\n")
          JS
        end
      end
    end

    def pages
      [ root_path, conversation_path(@conversation), settings_path, settings_account_path, settings_notifications_path,
        workspace_path(@agent.workspace), agent_page_path(@agent), workspace_connectors_path(@agent.workspace),
        workspace_credentials_path(@agent.workspace) ]
    end
end
