require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# A check at 1280 in the paperwork look: the Settings sidebar's icons
# and the connector tiles were purple, brown, olive and indigo, and the
# sidebars and a thread's header read pink. Every one of them is a colour of
# the palette, and nothing else.
class PaperworkPaletteTest < ApplicationSystemTestCase
  include AgentTestHelper

  # Green, paper, card, line, ink and sage, as a browser computes them.
  GREEN, SAGE = "rgb(31, 61, 47)", "rgb(223, 231, 216)"
  PALETTE = [ "rgb(31, 61, 47)", "rgb(250, 246, 238)", "rgb(255, 253, 248)", "rgb(228, 221, 207)", "rgb(29, 33, 30)", "rgb(223, 231, 216)" ].freeze

  setup do
    install_sidecar_settings
    stub_request(:get, %r{#{SIDECAR}/v1/}).to_return(body: { status: "idle", entries: [], cursor: nil, more: false }.to_json)
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the signed-in person
    @workspace = @agent.workspace
    @workspace.update!(self_serve: true)
  end

  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "at 1280, the sidebars, a thread's header and every tile and its icon are colours of the palette" do
    with_setting(:app, :paperwork_look, true) do
      page.current_window.resize_to(1280, 900)

      @workspace.update!(self_serve: false)
      visit settings_path
      assert_selector ".settings__nav .ui-tile[data-icon]", minimum: 3
      assert_palette ".settings__nav", "background-color"
      assert_palette_all ".settings__nav .ui-tile", "background-color"
      assert_palette_all ".settings__nav .ui-tile[data-icon]", "background-color", pseudo: "::before"
      assert_equal [ SAGE ], computed(".settings__nav .ui-tile", "background-color", nil).uniq, "every tile sage"
      assert_equal [ GREEN ], computed(".settings__nav .ui-tile[data-icon]", "background-color", "::before").uniq, "every icon green"

      visit connectors_path
      assert_selector ".ui-tile[data-initials]", minimum: 3
      assert_palette_all ".ui-tile[data-initials]", "background-color"
      assert_palette_all ".ui-tile[data-initials]", "color"

      @workspace.update!(self_serve: true)
      visit conversation_path(@agent.conversation)
      assert_selector ".chat__header"
      assert_palette ".chat-sidebar", "background-color"
      assert_includes PALETTE, seen(".chat__header"), "the thread's header, as seen"
    end
  ensure
    page.current_window.resize_to(1400, 1400)
  end

  private
    def assert_palette(selector, property, pseudo: nil)
      assert_includes PALETTE, computed(selector, property, pseudo).sole, "#{selector}#{pseudo} #{property}"
    end

    def assert_palette_all(selector, property, pseudo: nil)
      computed(selector, property, pseudo).each_with_index do |value, index|
        assert_includes PALETTE, value, "#{selector}#{pseudo} ##{index} #{property}"
      end
    end

    # The ground a reader sees behind `selector`: its own background, else the nearest one under it.
    def seen(selector)
      page.evaluate_script(<<~JS)
        (() => {
          for (let el = document.querySelector(#{selector.to_json}); el; el = el.parentElement) {
            const colour = getComputedStyle(el).backgroundColor
            if (colour !== "rgba(0, 0, 0, 0)" && colour !== "transparent") return colour
          }
          return "transparent"
        })()
      JS
    end

    def computed(selector, property, pseudo)
      page.evaluate_script(<<~JS)
        Array.from(document.querySelectorAll(#{selector.to_json}))
          .map(el => getComputedStyle(el, #{pseudo.to_json}).getPropertyValue(#{property.to_json}))
      JS
    end
end
