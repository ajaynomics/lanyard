require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Lane S: the home card page (home/show, home.css) stays light paper in every
# scheme, wears a solid top bar with a scroll hairline and safe-area padding, and
# honours reduced motion. The sign-up card has no colours, bar or motion of its
# own: it wears the app's (offer.css, tokens.css).
class SignUpAndCardUiTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup { install_sidecar_settings }
  teardown { remove_sidecar_settings }

  test "home's card page is light paper in any scheme, one theme colour" do
    sign_in_via_ajent
    get root_path

    assert_response :success
    assert_select "meta[name=color-scheme][content=light]", 1
    assert_select "meta[name=theme-color]", 1
    assert_select "meta[name=theme-color][content='#faf6ee']", 1
  end

  test "home's bar is solid paper with safe-area padding and a scroll hairline" do
    %w[ home.css ].each do |name|
      css = asset(name)
      scope = ".home"

      assert_match(/html:root:has\(#{Regexp.escape(scope)}\) \{[^}]*--background:/m, css, "#{name} sets :root paper tokens unlayered")
      bar = css[/:root:has\(#{Regexp.escape(scope)}\) \.app-header \{[^}]*\}/m]
      assert bar, "#{name} styles .app-header"
      assert_match(/height: calc\(var\(--header-height\) \+ env\(safe-area-inset-top\)\);/, bar)
      assert_match(/padding-top: env\(safe-area-inset-top\);/, bar)
      assert_match(/background: var\(--background\);/, bar)
      assert_match(/backdrop-filter: none;/, bar)
      assert_match(/border-bottom: 0;/, bar)
      supports = css[/@supports \(animation-timeline: scroll\(\)\) \{.*?\n  \}/m]
      assert supports, "#{name} draws a hairline on scroll"
      assert_match(/animation-timeline: scroll\(root\);/, supports)
      assert_match(/box-shadow: 0 1px 0 var\(--border\);/, supports)
    end
  end

  test "the sign-up card names no colour but the tokens', respects every safe area, and keeps still under reduced motion" do
    css = asset("offer.css")

    assert_no_match(/#\h{3,8}\b/, css.gsub(%r{/\*.*?\*/}m, ""))
    %w[ safe-area-inset-top safe-area-inset-right safe-area-inset-bottom safe-area-inset-left ].each { assert_includes css, "env(#{it})" }
    assert_match(/@media \(prefers-reduced-motion: reduce\) \{ &::details-content \{ transition: none; \} \}/, css)
  end

  test "home card pads for every safe area and styles the resend link button" do
    css = asset("home.css")

    %w[ safe-area-inset-right safe-area-inset-bottom safe-area-inset-left ].each do |inset|
      assert_includes css, "env(#{inset})", "home.css respects #{inset}"
    end
    assert_match(/\.home__step \.button\[data-variant="link"\]/, css)
  end

  test "home's card uses 100ms/160ms ease-out-in / ease-in-out motion and stops under reduced motion" do
    %w[ home.css ].each do |name|
      css = asset(name)

      assert_includes css, "--motion-press: 100ms;"
      assert_includes css, "--motion-fade: 160ms;"
      assert_includes css, "--ease-enter: cubic-bezier(0.2, 0, 0, 1);"
      assert_includes css, "--ease-exit: cubic-bezier(0.4, 0, 1, 1);"
      assert_match(/@media \(prefers-reduced-motion: reduce\) \{[^}]*transition: none;/m, css, "#{name} honours reduced motion")
    end
  end

  private
    def asset(name)
      Rails.application.assets.load_path.find(name).content
    end
end
