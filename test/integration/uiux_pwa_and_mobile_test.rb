require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class UiuxPwaAndMobileTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    install_sidecar_settings
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/12}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
  end
  teardown { remove_sidecar_settings }

  test "service worker ignores POST navigations, supports dark mode offline, and guards quiet notification close" do
    get pwa_service_worker_path
    assert_response :success
    assert_includes response.body, 'event.request.mode !== "navigate" || (event.request.method && event.request.method !== "GET")'
    assert_includes response.body, "meta name=color-scheme content='light dark'"
    assert_includes response.body, "if (quiet && notice.tag)"
  end

  test "manifest theme and background colours follow paperwork look" do
    with_setting(:app, :paperwork_look, false) do
      get pwa_manifest_path(format: :json)
      assert_response :success
      assert_equal "#ffffff", response.parsed_body["theme_color"]
      assert_equal "#ffffff", response.parsed_body["background_color"]
    end

    with_setting(:app, :paperwork_look, true) do
      get pwa_manifest_path(format: :json)
      assert_response :success
      assert_equal "#faf6ee", response.parsed_body["theme_color"]
      assert_equal "#faf6ee", response.parsed_body["background_color"]
    end
  end

  test "application and settings layouts emit PWA status bar meta tags, mobile settings theme-color, and morph-safe tab badge" do
    sign_in_via_ajent
    with_setting(:app, :paperwork_look, false) do
      get settings_path
      assert_response :success
      assert_select "meta[name=apple-mobile-web-app-status-bar-style][content=default]"
      assert_select "meta[name=apple-mobile-web-app-title]"
      assert_select "meta[name=theme-color][content='#f2f2f5'][media='(max-width: 959px) and (prefers-color-scheme: light)']"
      assert_select "#app_badge[data-native--tab-badge-count-value]"
    end
  end

  test "screen page opts out of Turbo snapshot cache" do
    sign_in_via_ajent
    user = User.find_by!(oidc_sub: "42") # tenancy-ok: test reads signed-in person
    agent = user.agents.sole
    agent.create_computer!(provider: "sprites", state: "on")
    conversation = create_conversation(agent)
    get conversation_screen_path(conversation)
    assert_response :success
    assert_select "meta[name=turbo-cache-control][content=no-cache]"
  end

  test "mobile list, native, canvas, and dark syntax stylesheets keep their fixes" do
    list_css = Rails.application.assets.load_path.find("list.css").content
    native_css = Rails.application.assets.load_path.find("native.css").content
    canvas_css = Rails.application.assets.load_path.find("canvas.css").content
    components_css = Rails.application.assets.load_path.find("components.css").content

    assert_no_match(/\.page:has\(> \.agent-groups\)/, list_css)
    assert_no_match(/\.page:has\(> \.agent-groups\)/, native_css)
    assert_includes list_css, ".page:has(.agents-header)"
    assert_includes native_css, ".page:has(.agents-header)"
    assert_no_match(/#faf6ee/, list_css)
    assert_no_match(/#e9e9eb/, list_css)
    assert_includes canvas_css, "font-size: max(var(--text-sm), var(--text-field-min));"
    assert_includes components_css, ":root:not(:where(:has(meta[name=color-scheme][content=light]))) .syntax-highlighting"
  end

  test "composer checks every file input and attachments checks batch length against max" do
    composer_js = Rails.application.assets.load_path.find("controllers/composer_controller.js").content
    attachments_js = Rails.application.assets.load_path.find("controllers/attachments_controller.js").content

    assert_includes composer_js, 'querySelectorAll("input[type=file]")'
    assert_includes attachments_js, "this.files.length + adding.length >= this.maxValue"
  end
end
