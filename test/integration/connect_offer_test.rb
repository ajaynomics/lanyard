require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# A new agent's first words offer Gmail and Calendar, one tap each, where the
# install can connect both; nowhere else, and not once the workspace has one.
class ConnectOfferTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  # Name-free, so it can never name the wrong app.
  UNVERIFIED_LINE = "During early access, Google will warn that it hasn’t checked us yet. " \
    "Tap “Advanced”, then the link that starts with “Go to”."

  test "with Google's app, the first message offers Gmail and Calendar, each a Connect from the gallery" do
    with_google_app do
      sign_in_via_ajent
      get conversation_path(starter.conversation)

      assert_select ".ui-bubble__text", Conversation::Opening::CONNECT_MESSAGE
      { "gmail" => "Connect Gmail", "calendar" => "Connect Calendar" }.each do |name, label|
        assert_select "form[action=?][data-turbo=false]", connectors_path(workspace_id: starter.workspace_id) do
          assert_select "input[name='connector[name]'][value=?]", name
          assert_select "input[name='connector[gallery]'][value=?]", name
          assert_select "button", label
        end
      end
    end
  end

  # /setup, where the sign-up card sends her, has just offered Google; home's card still says what isn't connected.
  test "someone who signed up on the card isn't asked again in her first chat, and home still says what isn't connected" do
    with_google_app do
      sign_in_via_ajent
      starter.workspace.update!(self_serve: true)
      with_setting(:app, :sign_up_card, true) do
        ApprovalPhone.create!(user: person, agent: starter, number: "6045550199", confirmed_at: Time.current)
        get setup_path
        assert_select "#setup_google button", 1
        get conversation_page_path(starter.conversation)
        assert_select ".chat__empty .chat__suggestion"
        assert_select ".chat__empty button", text: /Connect/, count: 0
        get root_path
        assert_select ".home-card__chips a", "Gmail not connected"
      end
    end
  end

  test "Connect Gmail and Connect Calendar come first, under the greeting, as primary buttons above the things to try" do
    with_google_app do
      sign_in_via_ajent
      get conversation_path(starter.conversation)

      assert_equal [ Conversation::Opening.new(starter, person: person).greeting, Conversation::Opening::CONNECT_MESSAGE ],
        css_select(".chat__empty .ui-bubble__text").map(&:text)
      buttons = css_select(".chat__empty button")
      assert_equal [ "Connect Gmail", "Connect Calendar", *Conversation::Opening.new(starter, person: person).suggestions ], buttons.map { it.text.strip }
      buttons.first(2).each { assert_equal [ "button", nil ], [ it["class"], it["data-variant"] ], "the primary button, not a suggestion chip" }
      buttons.drop(2).each { assert_equal "chat__suggestion", it["class"] }
    end
  end

  test "a new agent with a computer on opens on its thread, headless: the screen waits in More" do
    with_google_app do
      sign_in_via_ajent
      starter.computer&.destroy!
      starter.create_computer!(provider: "sprites", state: "on")
      get conversation_path(starter.conversation)

      assert_select "iframe", count: 0
      assert_select "a[href=?]", conversation_screen_path(starter.conversation), count: 1
      assert_select "#chat_actions a[href=?]", conversation_screen_path(starter.conversation), count: 1
      assert_select "form[action=?] button", connectors_path(workspace_id: starter.workspace_id), count: 2
    end
  end

  test "once it has both, no Connect button shows, only the things to try" do
    with_google_app do
      sign_in_via_ajent
      %w[ calendar gmail ].each { starter.workspace.mcp_servers.create!(user: person, name: it, url: "https://#{it}.example.test/mcp") }
      get conversation_path(starter.conversation)

      assert_equal Conversation::Opening.new(starter, person: person).suggestions, css_select(".chat__empty button").map { it.text.strip }
    end
  end

  test "without Google's app, nothing is offered" do
    with_setting(:connectors, :apps, {}) do
      sign_in_via_ajent
      get conversation_path(starter.conversation)

      assert_select ".ui-bubble__text", text: Conversation::Opening::CONNECT_MESSAGE, count: 0
      assert_select "input[name='connector[gallery]']", count: 0
    end
  end

  test "with the install's Google client ID unset, nothing is offered" do
    with_setting(:connectors, :apps, { google: { client_id: nil, client_secret: nil } }) do
      sign_in_via_ajent
      get conversation_path(starter.conversation)

      assert_select ".ui-bubble__text", text: Conversation::Opening::CONNECT_MESSAGE, count: 0
      assert_select "input[name='connector[gallery]']", count: 0
    end
  end

  test "the Gmail button adds the gallery's Gmail to the workspace and goes to Google's consent, with the install's client and its own address" do
    serve_google
    with_setting(:app, :url, "https://agents.example.test") do
      with_setting(:connectors, :apps, { google: { client_id: "install-client.apps.example.test", client_secret: "install-secret" } }) do
        sign_in_via_ajent
        post connectors_path(workspace_id: starter.workspace_id), params: { connector: { name: "gmail", gallery: "gmail" } }
      end
    end

    gmail = starter.workspace.mcp_servers.find_by!(name: "gmail")
    assert_equal [ "https://gmailmcp.googleapis.com/mcp/v1", "google", nil ], [ gmail.url, gmail.oauth_app, gmail.conversation_id ]
    assert_response :redirect
    consent = URI(response.location)
    assert_equal [ "https", "accounts.google.com", "/o/oauth2/v2/auth" ], [ consent.scheme, consent.host, consent.path ]
    query = Rack::Utils.parse_query(consent.query)
    assert_equal "install-client.apps.example.test", query["client_id"]
    assert_equal "https://agents.example.test/connectors/callback", query["redirect_uri"]
    assert_equal "https://www.googleapis.com/auth/gmail.modify", query["scope"]
    assert_not_includes response.location, "install-secret"
  end

  test "a self-serve workspace is offered both too" do
    with_google_app do
      sign_in_via_ajent
      starter.workspace.update!(self_serve: true)
      get conversation_path(starter.conversation)

      assert_select ".ui-bubble__text", Conversation::Opening::CONNECT_MESSAGE
      %w[ gmail calendar ].each { assert_select "input[name='connector[gallery]'][value=?]", it, count: 1 }
    end
  end

  test "in a self-serve workspace, Connect Gmail asks Google for the gallery's Gmail value" do
    serve_google
    with_setting(:app, :url, "https://agents.example.test") do
      with_setting(:connectors, :apps, { google: { client_id: "install-client.apps.example.test", client_secret: "install-secret" } }) do
        sign_in_via_ajent
        starter.workspace.update!(self_serve: true)
        post connectors_path(workspace_id: starter.workspace_id), params: { connector: { name: "gmail", gallery: "gmail" } }
      end
    end

    assert_equal "accounts.google.com", URI(response.location).host
    scope = Rack::Utils.parse_query(URI(response.location).query)["scope"]
    assert_equal [ "https://www.googleapis.com/auth/gmail.modify" ], scope.split
  end

  test "once the workspace has Calendar, only Gmail is offered" do
    with_google_app do
      sign_in_via_ajent
      starter.workspace.mcp_servers.create!(user: person, name: "calendar", url: "https://calendar.example.test/mcp")
      get conversation_path(starter.conversation)

      assert_select ".ui-bubble__text", Conversation::Opening::CONNECT_MESSAGE
      assert_select "input[name='connector[gallery]'][value=gmail]", count: 1
      assert_select "input[name='connector[gallery]'][value=calendar]", count: 0
    end
  end

  test "once it has both, nothing is offered" do
    with_google_app do
      sign_in_via_ajent
      starter.workspace.mcp_servers.create!(user: person, name: "calendar", url: "https://calendar.example.test/mcp")
      starter.workspace.mcp_servers.create!(user: person, name: "gmail", url: "https://gmail.example.test/mcp")
      get conversation_path(starter.conversation)

      assert_select ".ui-bubble__text", text: Conversation::Opening::CONNECT_MESSAGE, count: 0
      assert_select "input[name='connector[gallery]']", count: 0
    end
  end

  test "a Gmail added but never signed in (the person left Google's page) is still offered" do
    with_google_app do
      sign_in_via_ajent
      starter.workspace.mcp_servers.create!(McpServer.gallery_attributes(:gmail).merge(user: person, name: "gmail"))
      get conversation_path(starter.conversation)

      assert_select "input[name='connector[gallery]'][value=gmail]", count: 1
    end
  end

  test "a Gmail signed in at the gallery's value is not offered; one signed in before gmail.modify is offered again" do
    with_google_app do
      sign_in_via_ajent
      gmail = starter.workspace.mcp_servers.create!(McpServer.gallery_attributes(:gmail).merge(user: person, name: "gmail",
        oauth_tokens: { "access_token" => "made-up", "scope" => "https://www.googleapis.com/auth/gmail.modify" }))
      get conversation_path(starter.conversation)
      assert_select "input[name='connector[gallery]'][value=gmail]", count: 0

      gmail.update!(oauth_tokens: { "access_token" => "made-up", "scope" => "https://www.googleapis.com/auth/gmail.readonly" })
      get conversation_path(starter.conversation)
      assert_select "input[name='connector[gallery]'][value=gmail]", count: 1
    end
  end

  test "each Connect says which thread it was pressed in, so the sign-in comes back to it" do
    with_google_app do
      sign_in_via_ajent
      get conversation_path(starter.conversation)

      assert_select "form[action=?] input[type=hidden][name=return_to_conversation_id][value=?]",
        connectors_path(workspace_id: starter.workspace_id), starter.conversation.id.to_s, count: 2
    end
  end

  test "a Gmail a teammate added and never signed in to is not offered, since its name is theirs" do
    with_google_app do
      sign_in_via_ajent
      teammate = create_user(name: "Tess").tap { starter.workspace.memberships.create!(user: it, role: "member") }
      starter.workspace.mcp_servers.create!(McpServer.gallery_attributes(:gmail).merge(user: teammate, name: "gmail"))
      get conversation_path(starter.conversation)

      assert_select "input[name='connector[gallery]'][value=gmail]", count: 0
      assert_select "input[name='connector[gallery]'][value=calendar]", count: 1
    end
  end

  # Until Google verifies the app, its sign-in warns first (APP__GOOGLE_UNVERIFIED):
  # each Connect Gmail says how to get past it, and so does the setup page the welcome email goes to.
  test "while Google hasn't verified the app, each Connect Gmail and the setup page her welcome email opens say how to get past its warning" do
    with_google_app do
      with_setting(:app, :google_unverified, true) do
        sign_in_via_ajent
        line = UNVERIFIED_LINE

        get conversation_path(starter.conversation)
        assert_select ".chat__empty", text: /#{Regexp.escape(line)}/
        get connectors_path(workspace_id: starter.workspace_id)
        assert_select "#gallery_gmail", text: /#{Regexp.escape(line)}/
        assert_select "#gallery_calendar", text: /Tap “Advanced”/, count: 0

        starter.update_column(:phone_number, "4165550123")
        assert_match %r{^http://\S+/setup\r?$}, WelcomeMailer.welcome(person, starter).body.to_s
        get setup_path
        assert_select "#setup_google", text: /#{Regexp.escape(line)}/
      end
    end
  end

  test "once Google has verified the app, nothing says so" do
    with_google_app do
      sign_in_via_ajent
      get conversation_path(starter.conversation)
      assert_no_match(/Tap “Advanced”/, response.body)
      get connectors_path(workspace_id: starter.workspace_id)
      assert_no_match(/Tap “Advanced”/, response.body)

      starter.update_column(:phone_number, "4165550123")
      assert_no_match(/Tap “Advanced”/, WelcomeMailer.welcome(person, starter).body.to_s)
    end
  end

  test "pressing Connect Gmail again, after leaving Google's page, goes back to Google with the same connector" do
    serve_google
    with_setting(:app, :url, "https://agents.example.test") do
      with_setting(:connectors, :apps, { google: { client_id: "install-client.apps.example.test", client_secret: "install-secret" } }) do
        sign_in_via_ajent
        2.times { post connectors_path(workspace_id: starter.workspace_id), params: { connector: { name: "gmail", gallery: "gmail" } } }
      end
    end

    assert_equal 1, starter.workspace.mcp_servers.where(name: "gmail").count
    assert_response :redirect
    assert_equal "accounts.google.com", URI(response.location).host, "not the connectors page with \"Name is taken\""
  end

  # A walk-through: her first text took the greeting and Connect away, unconnected.
  test "after her first message, the greeting and Connect stay until Gmail and Calendar are connected" do
    with_google_app do
      sign_in_via_ajent
      streams = capture_turbo_stream_broadcasts(starter.conversation) do
        starter.conversation.messages.create!(entry_key: "1", entry_id: 1, role: "user", content: "Hi")
      end
      assert_not_includes streams.map { it["action"] }, "remove", "the live page keeps them too"

      get conversation_path(starter.conversation)
      assert_select ".chat__empty[data-connect]" do
        assert_select ".ui-bubble__text", Conversation::Opening.new(starter, person: person).greeting
        assert_select "button", "Connect Gmail"
        assert_select "button", "Connect Calendar"
      end
    end
  end

  test "after her first message, once Gmail and Calendar are connected, the greeting and Connect are gone" do
    with_google_app do
      sign_in_via_ajent
      %w[ calendar gmail ].each { starter.workspace.mcp_servers.create!(user: person, name: it, url: "https://#{it}.example.test/mcp") }
      streams = capture_turbo_stream_broadcasts(starter.conversation) do
        starter.conversation.messages.create!(entry_key: "1", entry_id: 1, role: "user", content: "Hi")
      end
      assert_includes streams.map { it["action"] }, "remove"

      get conversation_path(starter.conversation)
      assert_select ".chat__empty", count: 0
      assert_select "input[name='connector[gallery]']", count: 0
    end
  end

  private
    def person = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads the person it signed in

    def starter = person.agents.sole

    # Google's shape: the MCP server's metadata names accounts.google.com,
    # which publishes only an OpenID configuration (as McpServerTest serves it).
    def serve_google
      stub_request(:post, "https://gmailmcp.googleapis.com/mcp/v1").to_return(status: 401,
        headers: { "WWW-Authenticate" => %(Bearer resource_metadata="https://gmailmcp.googleapis.com/.well-known/oauth-protected-resource/mcp/v1") })
      stub_request(:get, %r{\Ahttps://gmailmcp\.googleapis\.com/\.well-known/oauth-protected-resource}).to_return(
        headers: { "Content-Type" => "application/json" },
        body: { resource: "https://gmailmcp.googleapis.com/mcp/v1", authorization_servers: [ "https://accounts.google.com" ] }.to_json)
      stub_request(:get, "https://accounts.google.com/.well-known/oauth-authorization-server").to_return(status: 404)
      stub_request(:get, "https://accounts.google.com/.well-known/openid-configuration").to_return(
        headers: { "Content-Type" => "application/json" },
        body: { issuer: "https://accounts.google.com", authorization_endpoint: "https://accounts.google.com/o/oauth2/v2/auth",
                token_endpoint: "https://oauth2.googleapis.com/token", code_challenge_methods_supported: %w[ plain S256 ],
                scopes_supported: %w[ openid email profile ] }.to_json)
    end

    def with_google_app(&) = with_setting(:connectors, :apps, { google: { client_id: "made-up-client.apps.example.test" } }, &)
end
