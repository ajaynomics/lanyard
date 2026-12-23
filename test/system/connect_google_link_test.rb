require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# The welcome email's connect link, opened on a phone with no sign-in to the app: one button, whose POST alone issues
# a Google start (GoogleAccountStart), which binds her Gmail to this assistant at today's scope. An expired
# or used link says only how to get a new one, and starts OAuth for no one. Google itself is never reached: its
# sign-in address is this test server's for the test (AccountGrant::AUTHORIZE), and the address the browser lands
# on is read.
class ConnectGoogleLinkTest < ApplicationSystemTestCase
  include AgentTestHelper

  GMAIL_SCOPE = "https://www.googleapis.com/auth/gmail.modify".freeze
  EXPIRED = "This link has expired. Ask Bari for a new one.".freeze

  setup do
    install_sidecar_settings
    stub_request(:get, %r{\A#{SIDECAR}/v1/})
      .to_return(body: { status: "idle", failure: nil, pendingInputs: [], queued: [], entries: [], cursor: nil, more: false }.to_json)
    @connectors = Rails.application.config.x.connectors
    Rails.application.config.x.connectors = @connectors.to_h.merge(apps: { google: { client_id: "instance-id", client_secret: "instance-secret" } })
    @user = create_user(name: "Robin Lee", email: "robin@example.com")
    @agent = name_agent(@user.agents.sole, "Bari")
    @agent.workspace.update!(self_serve: true)
    create_conversation(@agent)
    page.current_window.resize_to(390, 844)
  end

  teardown do
    Rails.application.config.x.connectors = @connectors
    remove_sidecar_settings
  end

  test "at 390, signed out, the welcome's link has one button, and it reaches Google's sign-in for her Gmail" do
    admitted do
      visit welcome_connect_path
      assert_no_current_path sign_in_path
      assert_button "Connect Gmail", count: 1

      # Held once, to see the button while it waits; then let through to Google.
      page.execute_script("document.addEventListener('submit', event => event.preventDefault(), { once: true })")
      click_on "Connect Gmail"
      assert_button "Opening Google…", disabled: true
      refresh
      google = at_googles_door { click_on "Connect Gmail" }
      assert_includes Rack::Utils.parse_query(google.query)["scope"].to_s.split, GMAIL_SCOPE
    end
  end

  test "at 390, an expired link says only to ask Bari for a new one" do
    admitted do
      link = welcome_connect_path
      travel 30.days do
        visit link
        assert_text EXPIRED
        assert_no_button "Connect Gmail"
      end
    end
  end

  test "at 390, a used link says only to ask Bari for a new one, and its old button starts OAuth for no one" do
    admitted do
      link = welcome_connect_path
      visit link
      assert_button "Connect Gmail"

      # In another tab her sign-in goes through, and her Gmail connects as GoogleAccountStart#save_grant leaves it
      # from her link: the gallery's Gmail, turned on, with no search-only grant.
      within_window(open_new_window) do
        visit link
        at_googles_door { click_on "Connect Gmail" }
      end
      connector = GoogleAccountStart.sole.mcp_server
      assert_nil connector.gmail_grant
      connector.update!(enabled: true, oauth_tokens: { "access_token" => "synthetic", "refresh_token" => "synthetic" })

      starts = GoogleAccountStart.pluck(:id)
      at_googles_door(reached: false) { click_on "Connect Gmail" }
      assert_text EXPIRED
      visit link
      assert_text EXPIRED
      assert_no_button "Connect Gmail"
      assert_equal starts, GoogleAccountStart.pluck(:id), "a used link issues no new start"
    end
  end

  test "at 390, opening the link issues nothing: only its button starts Google's sign-in" do
    admitted do
      visit welcome_connect_path
      assert_button "Connect Gmail"
      assert_equal 0, GoogleAccountStart.count, "a GET, an email preview's included, issues no start"
    end
  end

  test "at 390, with a sign-in in progress, a second GET of the same link leaves that start alone" do
    admitted do
      link = welcome_connect_path
      visit link
      at_googles_door { click_on "Connect Gmail" }
      start = GoogleAccountStart.sole
      assert start.started_at, "her sign-in is in progress"

      within_window(open_new_window) do
        visit link
        assert_button "Connect Gmail"
      end
      assert_equal [ start.id, start.state_digest ], GoogleAccountStart.sole.values_at(:id, :state_digest),
        "the second GET replaced nothing"
    end
  end

  test "at 390, the step after meeting her connects Gmail in one press, with the same link as the email" do
    post_code_connect_at(390, 844)
  end

  test "at 1280, the step after meeting her connects Gmail in one press, with the same link as the email" do
    post_code_connect_at(1280, 800)
  end

  private
    # Signed in as Robin, her cell confirmed: one /setup page ("Say hello to …"), with her Connect Google button
    # right on the page as the Google bundle POST, so one press reaches Google.
    def post_code_connect_at(width, height)
      page.current_window.resize_to(width, height)
      admitted do
        sign_in_via_ajent(subject: @user.oidc_sub, email: @user.email, name: @user.name)
        ApprovalPhone.create!(user: @user, agent: @agent, number: "6045550199", confirmed_at: Time.current)
        visit setup_path
        assert_selector "h1", text: /\ASay hello to /
        assert_no_link "Connect Google"

        within "#setup_google" do
          assert_text "Connect Gmail, Google Calendar and Google Drive so Bari can work with your email, calendar and files."
          assert_no_link "Connect Google"
          action = find_button("Connect Google").ancestor("form")[:action]
          assert_equal google_bundle_sign_in_path(workspace_id: @agent.workspace_id), URI(action).request_uri
        end
        save_screenshot(Rails.root.join("tmp/screenshots/setup-connect-#{width}.png"))

        google = at_googles_door { click_on "Connect Google" }
        assert_includes Rack::Utils.parse_query(google.query)["scope"].to_s.split, GMAIL_SCOPE
      end
    end

    def admitted(&) = with_setting(:access, :emails, [ @user.email ], &)

    # Her link to connect Gmail, as welcome emails sent before 23 Dec 2026 carry it, as the path her phone opens.
    def welcome_connect_path = URI(Agent::GmailConnect.link(@agent.reload)).path

    DOOR = "/google-sign-in-door".freeze

    # Google's sign-in address, while the block runs, is a page on this test server that doesn't exist: where the
    # browser lands, with the query the app sent, is read there and nothing leaves the machine.
    def at_googles_door(reached: true, &)
      door_url = "#{Capybara.current_session.server.base_url}#{DOOR}"
      stub_const(DurableAssistants::Google::AccountGrant, :AUTHORIZE, door_url) do
        stub_const(McpServer::GoogleBundle, :SIGN_IN_PAGE, door_url) do
          yield
          if reached
            assert_current_path DOOR, ignore_query: true
            return URI(page.current_url)
          else
            assert_no_current_path DOOR, ignore_query: true
          end
        end
      end
    end
end
