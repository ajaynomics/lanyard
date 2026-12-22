require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Lane S: the sign-up card (sign_ups/edit, handle.css) and the home card page
# (home/show, home.css) stay light paper in every scheme, wear a solid top bar
# with a scroll hairline and safe-area padding, use the green and red, and
# honour reduced motion.
class SignUpAndCardUiTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup { install_sidecar_settings }
  teardown { remove_sidecar_settings }

  test "home's card page is light paper in any scheme, matching the sign-up card's meta tags" do
    sign_in_via_ajent
    get root_path

    assert_response :success
    assert_select "meta[name=color-scheme][content=light]", 1
    assert_select "meta[name=theme-color]", 1
    assert_select "meta[name=theme-color][content='#faf6ee']", 1
  end

  test "home and sign-up bars are solid paper with safe-area padding and a scroll hairline" do
    %w[ home.css handle.css ].each do |name|
      css = asset(name)
      scope = name == "home.css" ? ".home" : ".handle--offer"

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

  test "sign-up card uses the green and destructive red, safe areas, link buttons and two-form grid span" do
    css = asset("handle.css")

    assert_no_match(/#1f3d2f/i, css, "replaced by the green #1e3b2f")
    assert_no_match(/#b84f1f/i, css, "replaced by paperwork destructive #b42318")
    assert_match(/--green: #1e3b2f;/, css)
    assert_match(/--error: #b42318;/, css)
    assert_match(/\.handle__field:has\(\[aria-invalid="true"\]\)/, css)
    link = css[/\.handle \.button\[data-variant="link"\] \{[^}]*\}/m]
    assert_includes link.to_s, "color: inherit;"
    refute_includes link.to_s, "--handle-dark"
    assert_match(/&:has\(\.handle__form ~ \.handle__form\) \.handle__intro \{ grid-row: 1 \/ span 2; \}/, css)
    assert_match(/env\(safe-area-inset-bottom\)/, css)
  end

  test "home card pads for every safe area and styles the resend link button" do
    css = asset("home.css")

    %w[ safe-area-inset-right safe-area-inset-bottom safe-area-inset-left ].each do |inset|
      assert_includes css, "env(#{inset})", "home.css respects #{inset}"
    end
    assert_match(/\.home__step \.button\[data-variant="link"\]/, css)
  end

  test "home and sign-up cards use 100ms/160ms ease-out-in / ease-in-out motion and stop under reduced motion" do
    %w[ home.css handle.css ].each do |name|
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
