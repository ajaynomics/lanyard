require "application_system_test_case"
require_relative "../../test_helpers/agent_test_helper"

# "My assistant sends me a link, to connect my Gmail or to see her
# screen. I open it and land where it says. An old or tampered link is refused."
#
# Her Gmail link opens with no sign-in to the app, for anyone who has it
# (Agent::GmailConnect): the Google start it issues is for her owner's own
# address, and another account connects nothing (google_link_connects_thread_test).
# Her screen link asks for a sign-in, and someone signed in who isn't the
# owner gets the approved words; once they sign out and the owner signs in,
# the same link still works, within its 10 minutes.
#
# Robin is a self-serve owner; Juniper is her assistant; Sam is someone else,
# with a workspace of his own. Juniper's links come from her own calls, as the
# sidecar makes them (Tool::LinkToConnect, Tool::ScreenLink); the sidecar
# itself is a stand-in.
class LinkSharingTest < ApplicationSystemTestCase
  include AgentTestHelper

  ROBIN = { name: "Robin", email: "robin@example.com" }.freeze
  SAM_EMAIL = "sam@example.com".freeze
  OWNER_ONLY = "This link is for the assistant’s owner".freeze
  SIGNED_IN_AS = "You’re signed in as #{SAM_EMAIL}. To use it, sign out and sign in as the owner, or ask the owner to open it.".freeze
  EXPIRED = "This link has expired".freeze
  CONNECT_GMAIL = "Connect your Gmail".freeze
  LINK_EXPIRED = "Link expired".freeze
  NOT_ON_FILE = "This page isn’t on file.".freeze

  setup do
    install_sidecar_settings
    stub_request(:get, %r{\A#{SIDECAR}/v1/})
      .to_return(body: { status: "idle", failure: nil, pendingInputs: [], queued: [], entries: [], cursor: nil, more: false }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/computer}).to_return(body: { waking: "warm" }.to_json)
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/12/wakes?}).to_return(status: 202, body: "{}")
    # Gmail is offered where the install has its Google app.
    @connectors = Rails.application.config.x.connectors
    Rails.application.config.x.connectors = @connectors.to_h.merge(apps: { google: { client_id: "instance-id", client_secret: "instance-secret" } })
    # The page a person is shown, not the developer's exception page the test server would show (agent_groups_test).
    @detailed = Rails.application.env_config["action_dispatch.show_detailed_exceptions"]
    Rails.application.env_config["action_dispatch.show_detailed_exceptions"] = false

    sign_in_as_robin
    @robin = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @robin.update!(username: "robin")
    @juniper = name_agent(@robin.agents.sole, "Juniper")
    @juniper.workspace.update!(self_serve: true)
    @juniper.computer&.destroy!
    @juniper.create_computer!(provider: "sprites", state: "on")
    @conversation = create_conversation(@juniper)
    @sam = create_user(name: "Sam", email: SAM_EMAIL).tap { it.update!(username: "sam") }
  end

  teardown do
    Rails.application.env_config["action_dispatch.show_detailed_exceptions"] = @detailed
    Rails.application.config.x.connectors = @connectors
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "Robin taps the screen link Juniper sent her, signs in, and lands on Juniper's live screen" do
    link = screen_link
    Capybara.reset_sessions! # her phone, not signed in here
    visit link
    assert_current_path sign_in_path

    sign_in_as_robin
    assert_current_path conversation_screen_path(@conversation)
    assert_selector "[data-controller~=screen] [data-screen-target=display]"
  end

  test "Robin taps the Gmail link Juniper sent her and lands on one Connect Gmail button" do
    visit gmail_link

    assert_selector "h1", exact_text: CONNECT_GMAIL
    assert_text "Juniper reads your mail and drafts replies for you to send."
    assert_button "Connect Gmail"
  end

  test "Sam, signed in, opens Juniper's Gmail link on the same page, with no sign-in asked and no one's address on it, within its 30 minutes" do
    issued = Time.current
    link = gmail_link
    Capybara.reset_sessions!
    sign_in_as_sam
    travel_to(issued + Tool::LinkToConnect::LASTS - 1.minute) do
      visit link
      assert_selector "h1", exact_text: CONNECT_GMAIL
      assert_button "Connect Gmail"
      [ OWNER_ONLY, ROBIN[:email], SAM_EMAIL ].each { assert_no_text it }
    end
  end

  test "Sam, signed in, opens Juniper's screen link and is told it's for her owner; once he signs out, Robin opens the same link within its 10 minutes" do
    issued = Time.current
    link = screen_link
    Capybara.reset_sessions!
    sign_in_as_sam
    with_setting(:app, :name, "Example") do
      visit link
      assert_owner_only
    end
    assert_no_selector "[data-screen-target=display]"

    within("h1 + [role=status]") { click_on "sign out" }
    assert_current_path sign_in_path
    travel_to(issued + Tool::ScreenLink::LASTS - 1.minute) do
      sign_in_as_robin
      visit link
      assert_current_path conversation_screen_path(@conversation)
      assert_selector "[data-controller~=screen] [data-screen-target=display]"
    end
  end

  # A screen link opened signed out asks for a sign-in first, and goes on to the link after it; the Gmail link asks none.
  test "Sam, signed out, is asked to sign in at the screen link and once signed in is told it's for her owner; the Gmail link asks no sign-in" do
    link = screen_link
    Capybara.reset_sessions!
    visit link
    assert_current_path sign_in_path
    assert_no_text OWNER_ONLY

    with_setting(:app, :name, "Example") do
      sign_in_as_sam
      assert_owner_only
    end

    Capybara.reset_sessions!
    visit gmail_link
    assert_selector "h1", exact_text: CONNECT_GMAIL
    assert_no_text OWNER_ONLY
  end

  test "an old or tampered Gmail link says it has expired, even to Robin" do
    issued = Time.current
    link = gmail_link

    visit tampered(link)
    assert_expired
    travel_to(issued + Tool::LinkToConnect::LASTS + 1.minute) do
      visit link
      assert_expired
    end
  end

  test "an old or tampered screen link is refused, even to Robin" do
    issued = Time.current
    link = screen_link

    visit tampered(link)
    assert_screen_refused
    travel_to(issued + Tool::ScreenLink::LASTS + 1.second) do
      visit link
      assert_screen_refused
    end
  end

  private
    def sign_in_as_robin = sign_in_via_ajent(**ROBIN)

    def sign_in_as_sam = sign_in_via_ajent(subject: @sam.oidc_sub, email: SAM_EMAIL, name: "Sam")

    # The link Juniper sends, as the path a phone opens.
    # The app sends her owner the link itself (Tool::LinkToConnect); the path it opens.
    def gmail_link = URI(Tool::LinkToConnect.link(@conversation.agent, "gmail")).path

    # Bare, as a text autolinks it.
    def screen_link = URI("https://#{her_link("screen_link", {})}").path

    # Her call, as the sidecar makes it, and the link it gives her.
    def her_link(tool, arguments)
      call_id = "toolu_#{tool}_#{@conversation.invocations.count + 1}"
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation.reload, task_id: payload[:taskId], call_id: call_id, tool: tool, arguments: arguments,
        digest: payload[:digest]).deep_stringify_keys.dig("result", "link").tap { assert it, "Juniper got a link from #{tool}" }
    end

    def tampered(path) = path.sub(/.\z/) { it == "a" ? "b" : "a" }

    # The approved words, for Sam signed in: whose it is and who he is, naming neither Juniper nor Robin.
    def assert_owner_only
      assert_title "Owner only · Example"
      assert_selector "h1", exact_text: OWNER_ONLY
      assert_selector "h1 + [role=status]", exact_text: SIGNED_IN_AS, normalize_ws: true
      assert_selector "h1 + [role=status] button", exact_text: "sign out"
      [ EXPIRED, NOT_ON_FILE, "Juniper", "Robin", ROBIN[:email] ].each { assert_no_text it }
    end

    def assert_expired
      assert_selector "h1", exact_text: LINK_EXPIRED
      assert_no_text OWNER_ONLY
      assert_no_button "Connect Gmail"
    end

    # Refused: an old or changed screen link opens no screen, and says nothing of whose it is.
    def assert_screen_refused
      assert_selector "h1", text: Regexp.union(EXPIRED, NOT_ON_FILE)
      assert_no_text OWNER_ONLY
      assert_no_selector "[data-screen-target=display]"
    end
end
