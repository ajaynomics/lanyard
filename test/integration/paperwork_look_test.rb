require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# An install that opts in (APP__PAPERWORK_LOOK) wears the office's paperwork:
# the ground, paper and ink of the site, its self-hosted faces, and Settings
# that call the assistant "her", in plain words. Off by default, when the app
# looks and reads as it did.
class PaperworkLookTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: test reads the person it signed in
  end

  test "off by default, the app looks and reads as it did" do
    get agent_path(@agent)

    assert_select "html.paperwork", count: 0
    assert_select "meta[name=theme-color][content='#ffffff']"
    assert_select "#agent_title_help", text: /beside its name in your list of agents\. It’s told its title from the next message\./
    assert_select "#agent_notifications", text: /reaches your Watch and comes through a Focus\./
  end

  test "on, the page carries the paperwork look, from tokens.css and the app's own fonts" do
    with_setting(:app, :paperwork_look, true) { get agent_path(@agent) }

    assert_select "html.paperwork"
    assert_select "meta[name=theme-color][content='#faf6ee']"

    tokens = Rails.application.assets.load_path.find("tokens.css").content
    brand = Rails.application.assets.load_path.find("brand.css").content
    paperwork = tokens[/:root\.paperwork \{.*?\n\}/m]
    assert paperwork, "tokens.css sets the paperwork look's tokens on :root.paperwork"
    { "--background" => "#faf6ee", "--card" => "#fffdf8", "--foreground" => "#1d211e", "--border" => "#e4ddcf", "--muted-foreground" => "#5d655f" }.each do |token, value|
      assert_includes paperwork, "#{token}: #{value};"
    end
    %w[ Atkinson\ Hyperlegible\ Next Redaction ].each { assert_includes paperwork, %("#{it}") }
    assert_no_match(/JetBrains/, tokens + brand)

    %w[ atkinson-hyperlegible-next-var redaction-bold ].each do |font|
      assert Rails.application.assets.load_path.find("#{font}.woff2"), "#{font}.woff2 is served by the app itself"
      assert_includes brand, %[url("#{font}.woff2")]
    end
  end

  # A live check on a live install: the Models page had Bricolage, Inter and a blue Save, not the sign-in's faces and green.
  test "on, a signed-in screen wears the sign-in's faces and green from tokens.css, and off it keeps the install's" do
    workspace = Workspace.make(name: "Pilot", owner: User.find_by!(oidc_sub: "42")) # tenancy-ok: the person this test signed in
    tokens = Rails.application.assets.load_path.find("tokens.css").content
    paperwork = tokens[/:root\.paperwork \{.*?\n\}/m]
    sign_in = Rails.application.assets.load_path.find("sign_in.css").content[/:root\.paperwork body:is\(.*?\n  \}/m]

    { "--font-sans" => %("Atkinson Hyperlegible Next"), "--font-heading" => %("Redaction"), "--brand" => "#1f3d2f" }.each do |token, value|
      assert_match(/^\s*#{token}: #{Regexp.escape(value)}[,;]/, paperwork, "tokens.css sets #{token} to the sign-in's #{value} on :root.paperwork")
      assert_includes sign_in, value, "the sign-in page wears #{value} too"
    end
    assert_match(/^\s*--brand: oklch\(0\.52 0\.19 var\(--accent-hue\)\);/, tokens[/^:root \{.*?\n\}/m], "the install's own blue stays the default")

    with_setting(:app, :paperwork_look, true) { get workspace_credentials_path(workspace) }
    assert_response :success
    assert_select "html.paperwork"
    assert_select "link[rel=stylesheet][href*='/tokens-']"

    get workspace_credentials_path(workspace)
    assert_select "html.paperwork", count: 0
    assert_select "link[rel=stylesheet][href*='/tokens-']"
  end

  # A recheck at 390: the way back ("‹ Settings") was still the install's blue (--link), as was the focus ring.
  test "on, links and focus rings are the sign-in's green, in light and dark, with no blue of the install's left" do
    tokens = Rails.application.assets.load_path.find("tokens.css").content
    light = tokens[/:root\.paperwork \{.*?\n\}/m]
    dark = tokens[/:root\.paperwork:not\(.*?\n  \}/m]
    assert_match(/^\s*--link: #1f3d2f;/, light)
    assert_match(/^\s*--ring: #1f3d2f;/, light)
    assert_match(/^\s*--link: #9cc3a8;/, dark)
    assert_match(/^\s*--ring: #9cc3a8;/, dark)
  end

  # A check at 1280: the Settings icons and connector tiles were a rainbow, and the sidebars and a thread's
  # header read pink (oklch mixed with transparent). Tiles, bars and sidebars each take a token, set to the palette
  # in the paperwork look.
  test "tiles, bars and sidebars take a token each: sage tiles with green icons, and paper bars and sidebars, in the paperwork look" do
    asset = ->(name) { Rails.application.assets.load_path.find(name).content }
    tokens, settings, layout = asset.("tokens.css"), asset.("settings.css"), asset.("layout.css")

    tile = settings[/^  \.ui-tile \{.*?\n  \}/m]
    assert tile, "settings.css styles the tile"
    assert_match(/background: var\(--tile\); color: var\(--tile-foreground\);/, tile)
    assert_no_match(/--avatar|data-colour|oklch\(|#\h{3,8}\b/, tile, "no colour of a tile's own")
    assert_not_includes ApplicationController.helpers.connector_tile("Gmail"), "data-colour"

    paperwork = tokens[/:root\.paperwork \{.*?\n\}/m]
    assert_match(/^\s*--bar: var\(--background\);/, paperwork)
    assert_match(/^\s*--sidebar: var\(--background\);/, paperwork)
    assert_match(/^\s*--tile: var\(--bubble\);/, paperwork, "sage, #dfe7d8")
    assert_match(/^\s*--tile-foreground: var\(--brand\);/, paperwork, "green, #1f3d2f")
    [ [ layout, ".chat-sidebar", "--sidebar" ], [ settings, ".settings__nav", "--sidebar" ], [ layout, ".chat__header", "--bar" ],
      [ layout, ".app-header", "--bar" ] ].each do |css, selector, token|
      assert_match(/#{Regexp.escape(selector)} \{[^}]*background: var\(#{token}\)/m, css, "#{selector} takes #{token}")
    end
    [ layout, settings ].each { assert_no_match(/color-mix\(in oklch, var\(--(background|muted)\) \d+%, transparent\)/, it) }
  end

  test "on, Settings calls her her, by the name she was given at sign-up, in plain words" do
    @agent.name_at_sign_up!("Robin")
    with_setting(:app, :paperwork_look, true) { get agent_path(@agent) }

    assert_select "h1", "Robin"
    assert_select "#agent_title_help", "What Robin does, beside her name in your list. She’s told her title from the next message."
    assert_select "#agent_notifications", text: /A card waiting on you makes a sound, reaches your watch and comes through even when your phone is set to quiet\./
    assert_select "#agent_notifications", text: /\bFocus\b|\bWatch\b/, count: 0
    assert_select "#agent_pause", text: /Pausing stops Robin at her next step/
    assert_select ".ui-group__help", text: /A new name keeps her threads/
  end

  # The priority line names the watch only where Settings offers one: a self-serve workspace has no Apple Watch
  # (SettingsHelper#settings_groups), so its line is the approved one, without it.
  test "on, the priority line names the watch where Settings shows the Apple Watch, and not where it hides it" do
    with_setting(:app, :paperwork_look, true) { get agent_path(@agent) }
    assert_select "a[href=?]", settings_watches_path
    assert_select "#agent_notifications", text: /A card waiting on you makes a sound, reaches your watch and comes through even when your phone is set to quiet\./

    @agent.workspace.update!(self_serve: true)
    with_setting(:app, :paperwork_look, true) { get agent_path(@agent) }
    assert_select "a[href=?]", settings_watches_path, count: 0
    assert_select "#agent_notifications", text: /A card waiting on you makes a sound and comes through even when your phone is set to quiet\./
    assert_select "#agent_notifications", text: /watch/i, count: 0
  end
end
