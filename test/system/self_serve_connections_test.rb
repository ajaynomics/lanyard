require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# A self-serve owner's Connections, at a phone's width and a
# laptop's: Google's three only, no other server and no client ID of her own.
class SelfServeConnectionsSystemTest < ApplicationSystemTestCase
  include AgentTestHelper

  setup do
    install_sidecar_settings
    stub_request(:get, %r{#{SIDECAR}/v1/}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
    sign_in_via_ajent
    @workspace = User.find_by!(oidc_sub: "42").personal_workspace # tenancy-ok: the signed-in person
    @workspace.update!(self_serve: true)
  end

  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "a self-serve owner's Connections offer Gmail, Google Calendar and Google Drive and Docs only" do
    [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
      page.current_window.resize_to(width, height)
      visit workspace_connectors_path(@workspace)

      assert_selector "h1", text: "Connections"
      assert_text "Let her use your Google account. She reads on her own. What she checks with you first is set under “Before she acts” in Your account."
      assert_selector "#gallery_gmail", text: "She reads your mail and drafts replies for you to send."
      assert_selector "#gallery_calendar", text: "She sees your events, and adds and changes them."
      assert_selector "#gallery_drive", text: "She finds and reads the Drive files you pick for her, and sees who they’re shared with."
      assert_not page.has_text?("Other services’ tools", wait: 0), "no tools intro at #{width}"
      assert_text "Nothing connected yet. Or text her “connect my Gmail” and she’ll send you the link."
      assert_text "Connect takes you to Google to sign in, then back here."
      %w[ gmail calendar drive ].each { assert_selector "#gallery_#{it} button", text: "Connect" }
      %w[ linear notion chat imap x slack github deepwiki ].each { assert_no_selector "#gallery_#{it}", wait: 0 }
      assert_no_selector "#another_server", wait: 0
      assert_not page.has_text?("Your own app’s client ID", wait: 0), "no client ID of her own at #{width}"
      assert_not page.has_text?("every agent can use its tools", wait: 0), "no tools line at #{width}"
    end
  ensure
    page.current_window.resize_to(1400, 1400)
  end

  # Under "Your connectors" an empty gap sat above the "Nothing connected yet" box. The box follows the heading
  # as the group's rows do, with nothing between them, at either width.
  test "the empty box sits right under Your connectors, with nothing between" do
    with_setting(:app, :paperwork_look, true) do
      [ [ 390, 844 ], [ 1280, 900 ] ].each do |width, height|
        page.current_window.resize_to(width, height)
        visit workspace_connectors_path(@workspace)

        assert_selector "#connectors .settings__empty", text: "Nothing connected yet."
        between = page.evaluate_script(<<~JS)
          (() => {
            const heading = document.querySelector("#connectors_yours"), box = document.querySelector("#connectors .settings__empty")
            const gap = parseFloat(getComputedStyle(heading.parentElement).rowGap)
            return { siblings: heading.nextElementSibling === box, space: box.getBoundingClientRect().top - heading.getBoundingClientRect().bottom - gap }
          })()
        JS
        assert between["siblings"], "the box is the heading's next element at #{width}"
        assert_in_delta 0, between["space"], 1, "no gap beyond the group's own at #{width}"
      end
    end
  ensure
    page.current_window.resize_to(1400, 1400)
  end

  test "her conversation's connectors offer the same three only" do
    conversation = create_conversation(User.find_by!(oidc_sub: "42").agents.sole) # tenancy-ok: the signed-in person's own

    visit conversation_connectors_path(conversation)

    %w[ gmail calendar drive ].each { assert_selector "#gallery_#{it} button", text: "Connect" }
    %w[ linear notion chat imap x slack github deepwiki ].each { assert_no_selector "#gallery_#{it}", wait: 0 }
    assert_no_selector "#another_server", wait: 0
  end
end
