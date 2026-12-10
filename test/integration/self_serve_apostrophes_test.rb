require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"

# A live check of a self-serve owner's screens: her pages' own
# words use a curly apostrophe (’), never a straight one. What she typed
# herself (her name, her assistant's, her business's) is hers and isn't
# checked, nor are form fields. Her account page has no "Approvals" heading
# and one "Name"; Connections says "Connected" and "Add one". The fast
# twin of the walk in self_serve_banned_words_test.rb.
class SelfServeApostrophesTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include EmailTestHelper

  # As self_serve_banned_words_test.rb has them.
  BANNED = [
    /\b(?:agents?|tools?|install(?:s|ed|ing|ation)?|threads?|tokens?|connectors?|claude|chatgpt|gpt|opus|sonnet|haiku|gemini|codex)\b/i,
    /\bAI\b/
  ].freeze

  # As the browser walk sets her up: mail for her assistant, at a short domain.
  setup do
    install_sidecar_settings
    install_email_settings
    Rails.application.config.x.mail[:domain] = "mail.example"
    sign_in_via_ajent
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @agent = @user.agents.sole
    @workspace = @agent.workspace
    @workspace.update!(self_serve: true)
    stub_request(:get, %r{#{SIDECAR}/v1/}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
  end

  teardown do
    remove_email_settings
    remove_sidecar_settings
  end

  test "none of her pages' own words is one of ours" do
    with_setting(:connectors, :apps, { google: { client_id: "made-up-client.apps.example.test" } }) do
      with_setting(:access, :admins, []) do
        found = her_screens.filter_map do |path|
          get path
          words = BANNED.flat_map { visible_text.scan(it) }.uniq(&:downcase)
          "#{path}: #{words.join(", ")}" if words.any?
        end
        assert_empty found, "Our words on her screens:\n#{found.join("\n")}"
      end
    end
  end

  test "with Gmail added, her connection's page, her conversation and How to reach her say connection, never connector" do
    with_setting(:connectors, :apps, { google: { client_id: "made-up-client.apps.example.test" } }) do
      gmail = @workspace.mcp_servers.create!(McpServer.gallery_attributes(:gmail).merge(name: "gmail", user: @user))
      found = [ connector_path(gmail), conversation_path(@agent.conversation || create_conversation(@agent)), agent_channels_path(@agent) ].filter_map do |path|
        get path
        assert_response :success, path
        words = (visible_text + " " + css_select("title").text).scan(/.{0,50}\bconnectors?\b.{0,30}/i)
        "#{path}: #{words.join(", ")}" if words.any?
      end
      assert_empty found, "Connector on her screens:\n#{found.join("\n")}"
    end
  end

  test "none of her pages' own words has a straight apostrophe" do
    with_setting(:connectors, :apps, { google: { client_id: "made-up-client.apps.example.test" } }) do
      with_setting(:app, :google_unverified, true) do
        with_setting(:access, :admins, []) do
          found = her_screens.filter_map do |path|
            get path
            assert_response :success, path
            "#{path}: #{straight(visible_text)}" if visible_text.include?("'")
          end
          assert_empty found, "Straight apostrophes on her screens:\n#{found.join("\n")}"
        end
      end
    end
  end

  test "her account page has no Approvals heading above Before she acts, and one way to its name" do
    get workspace_path(@workspace)
    assert_select "#approval_policy", text: /Before she acts/
    assert_select "#approval_policy h2", count: 0
    assert_select "h2", text: "Name", count: 0
    assert_select "input[name='workspace[app_name]']", count: 0
    assert_select ".page__actions a[href=?]", edit_workspace_path(@workspace), text: "Change name"
  end

  test "her Connections say Connected and Add one, an ordinary owner's as they were" do
    get workspace_connectors_path(@workspace)
    assert_select "#connectors_yours", text: "Connected"
    assert_select "#gallery_title", text: "Add one"

    @workspace.update!(self_serve: false)
    get workspace_connectors_path(@workspace)
    assert_select "#connectors_yours", text: "Your connections"
    assert_select "#gallery_title", text: "Add a connection"
  end

  private
    # Home, Settings and every place in her sidebar, and her assistant's sections, as the browser walk visits them; Models aside.
    def her_screens
      get settings_path
      paths = sidebar_paths
      get agent_page_path(@agent)
      ([ root_path, settings_path ] | paths | sidebar_paths | [ agent_page_path(@agent) ]) - [ workspace_credentials_path(@workspace) ]
    end

    def sidebar_paths
      css_select(".settings__nav a.settings-nav__link, .settings__nav a.settings-nav__section").map { URI(it["href"]).path }.uniq
    end

    # The page's own words: not its form fields, scripts or templates, nor what she named herself.
    def visible_text
      body = Nokogiri::HTML5(response.body).at("body").dup
      body.css("script, style, template, noscript, input, textarea, select, option").each(&:remove)
      [ @workspace.to_s, @agent.name, @user.name, @user.email ].compact_blank.uniq
        .reduce(body.text.squish) { |text, theirs| text.gsub(theirs, "") }
    end

    def straight(text) = text.scan(/.{0,40}'.{0,40}/).join(" | ")
end
