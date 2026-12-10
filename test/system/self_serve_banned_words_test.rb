require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/caldav_test_helper"

# A self-serve owner never meets our words on her own screens.
# Not "agent", "AI", a model's name, "tools", "install", "thread", "token" or "connector",
# on her home page or anywhere the Settings sidebar takes her, at a phone's
# width and a laptop's. Her Models page alone may name models: it is where she
# signs in to one. Whole words only, so "toolbar" and "rethreading" pass; any
# case, but "AI" only in capitals, so "said" and "Aim" pass. Only what she
# sees counts (page.text), not attributes.
class SelfServeBannedWordsSystemTest < ApplicationSystemTestCase
  include AgentTestHelper
  include EmailTestHelper
  include CaldavTestHelper

  BANNED = [
    /\b(?:agents?|tools?|install(?:s|ed|ing|ation)?|threads?|tokens?|connectors?|claude|chatgpt|gpt|opus|sonnet|haiku|gemini|codex)\b/i,
    /\bAI\b/
  ].freeze

  # Each text node a person sees, outside form fields, holding a straight apostrophe (the approved copy uses ’).
  STRAIGHT = <<~JS.freeze
    (() => {
      const skip = "script, style, template, noscript, input, textarea, select, option"
      const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT)
      const found = []
      while (walker.nextNode()) {
        const node = walker.currentNode, element = node.parentElement
        if (node.textContent.includes("'") && !element.closest(skip) && element.checkVisibility()) found.push(node.textContent.trim())
      }
      return found
    })()
  JS

  setup do
    install_sidecar_settings
    # Mail for her assistant, so How to reach her is in the sidebar and walked too. At a short domain:
    # the helper's own, agents.example, would put "agents" in every address.
    install_email_settings
    Rails.application.config.x.mail[:domain] = "mail.example"
    stub_request(:get, %r{#{SIDECAR}/v1/}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the signed-in person
    @workspace = @agent.workspace
    @workspace.update!(self_serve: true)
  end

  teardown do
    remove_email_settings
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "a self-serve owner's home and every Settings page but Models say none of our words, at 390 and 1280" do
    # She is no install admin: an admin's Settings have the install's own pages.
    with_setting(:access, :admins, []) do
      paths = her_screens
      [ settings_account_path, workspace_path(@workspace), workspace_connectors_path(@workspace), agent_page_path(@agent), agent_channels_path(@agent) ].each do |path|
        assert_includes paths, path, "the sidebar leads to #{path}"
      end

      found = [ [ 390, 844 ], [ 1280, 900 ] ].flat_map do |width, height|
        page.current_window.resize_to(width, height)
        paths.filter_map do |path|
          visit path
          assert_current_path path
          words = banned_words(page.text) + straight_apostrophes
          "#{path} at #{width}: #{words.join(", ")}" if words.any?
        end
      end
      assert_empty found, "Our words on a self-serve owner's screens:\n#{found.join("\n")}"
    end
  ensure
    page.current_window.resize_to(1400, 1400)
  end

  # A repeating wake-up's card fell back to "Allow add routine?", our name for it.
  test "a wake-up's card with no time of its own says Set a reminder?, on Needs you and on the card" do
    # Her own calendar, as every self-serve assistant has: without one there is no wake-up tool, so its card asks nothing.
    install_caldav(username: "agent-#{@agent.id}", password: "secret")
    @agent.update!(caldav_username: "agent-#{@agent.id}", caldav_password: "secret")
    conversation = @agent.conversation || create_conversation(@agent)
    card = conversation.invocations.create!(task_id: "7", call_id: "toolu_daily", tool_name: "add_routine",
      arguments: { "schedule" => "every day at 8am", "prompt" => "Brief me." }, digest: "daily", state: "awaiting_person", expires_at: 1.day.from_now)

    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      page.current_window.resize_to(width, height)
      visit approvals_path
      assert_selector "#approvals", text: "Set a reminder?"
      assert_no_text(/add routine/i)
      assert_empty banned_words(page.text), "Needs you at #{width}"

      visit approval_path(card)
      assert_selector ".approval", text: "Set a reminder?"
      assert_no_text(/add routine/i)
    end
  ensure
    remove_caldav
    page.current_window.resize_to(1400, 1400)
  end

  # An answered card showed its raw input and result. Hers is its title and state alone.
  test "an answered card shows Done and nothing raw beneath it" do
    conversation = @agent.conversation || create_conversation(@agent)
    card = conversation.invocations.create!(task_id: "7", call_id: "toolu_forgot", tool_name: "forget_note", arguments: { "key" => "door_code" },
      digest: "forgot", state: "succeeded", result: { "forgotten" => "door_code" }, expires_at: 1.day.from_now)

    visit approval_path(card)
    assert_selector ".ui-trace__title", text: "Done"
    find(".ui-trace summary").click
    assert_no_selector ".ui-trace .ui-code"
    assert_no_text "door_code"
    assert_no_text(/forget note/i)
  end

  # Invocation 54: a reminder she allowed that the calendar server then refused.
  # Its error names "agent", "HTTP 400" and an item's id; her card says only
  # that it didn't go through, in her thread and on its own page.
  test "a card she allowed that then failed says only that it didn't go through, at 390 and 1280" do
    conversation = create_conversation(@agent)
    conversation.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "Setting your reminder.",
      tool_calls: [ { "id" => "call_1", "name" => "add_routine" } ])
    error = "The calendar server couldn't save 00000000-0000-4000-8000-000000000001 (HTTP 400)."
    failed = conversation.invocations.create!(task_id: "7", call_id: "call_1", tool_name: "add_routine", digest: "d",
      arguments: { "at" => "2026-12-07T17:29", "prompt" => "Tell your owner: it's 17:29." }, state: "failed", error: error)
    failed.create_approval!(decision: "approve", decided_by: @agent.user)

    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      page.current_window.resize_to(width, height)
      [ conversation_path(conversation), approval_path(failed) ].each do |path|
        visit path
        within("##{failed.dom_target}") do
          assert_selector "[role=alert]", text: "Didn’t go through"
          assert_no_text "HTTP"
          assert_no_text "calendar server"
          assert_empty banned_words(find(:xpath, ".").text), "#{path} at #{width}"
        end
      end
    end
  ensure
    page.current_window.resize_to(1400, 1400)
  end

  private
    # Home, Settings, and every place and section of her assistant the sidebar
    # links to on a laptop, where it shows beside each page; Models aside.
    def her_screens
      page.current_window.resize_to(1280, 900)
      visit settings_path
      paths = sidebar_paths
      within(".settings__nav") { click_link @agent.name }
      assert_field "agent[name]", with: @agent.name
      ([ root_path, settings_path ] | paths | sidebar_paths) - [ workspace_credentials_path(@workspace) ]
    end

    def sidebar_paths
      all(".settings__nav a.settings-nav__link, .settings__nav a.settings-nav__section").map { URI(it[:href]).path }.uniq
    end

    def banned_words(text) = BANNED.flat_map { text.scan(it) }.uniq(&:downcase)

    # Not what she named herself: her name, her assistant's, her business's.
    def straight_apostrophes
      hers = [ @workspace.reload.to_s, @agent.reload.name, @agent.user.name, @agent.user.email ].compact_blank
      page.evaluate_script(STRAIGHT).map { |text| hers.reduce(text) { |left, name| left.gsub(name, "") } }
        .select { it.include?("'") }.map { "straight ' in “#{it}”" }
    end
end
