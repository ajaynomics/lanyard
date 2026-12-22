require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# The paperwork look (APP__PAPERWORK_LOOK) has three faces: Redaction for the H1, Atkinson Hyperlegible Next for
# everything else (an H2 and code included), and Nanum Pen Script where a note is handwritten. Its primary button,
# Save included, is the brand green from the shared tokens, on the sign-in page and signed-in pages alike.
class PaperworkFacesTest < ApplicationSystemTestCase
  include AgentTestHelper

  GREEN = "rgb(31, 61, 47)"
  SAGE = "rgb(223, 231, 216)"
  SAVE = "input[type=submit].button:not([data-variant]), .sign-in__door"

  teardown { OmniAuth.config.mock_auth[:ajent] = nil }

  # You has nothing to save since it lost the street address; its faces are still the brand's.
  test "the sign-in page, You and an agent's Instructions use the brand faces and a green Save" do
    with_setting(:app, :paperwork_look, true) do
      visit sign_in_path
      assert_brand_look "sign-in"

      sign_in_via_ajent
      agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the person this test signed in
      visit settings_account_path
      assert_brand_look "You", save: false
      visit agent_instructions_path(agent)
      assert_brand_look "Instructions"
    end
  end

  test "every icon tile in Settings and on Connections is sage with a green mark" do
    with_setting(:app, :paperwork_look, true) do
      sign_in_via_ajent
      workspace = User.find_by!(oidc_sub: "42").workspaces.sole # tenancy-ok: the person this test signed in
      { "Settings" => settings_path, "Connections" => workspace_connectors_path(workspace) }.each do |name, path|
        visit path
        assert_selector ".ui-tile"

        tiles = page.evaluate_script(<<~JS)
          [ ...document.querySelectorAll(".ui-tile") ].map(tile => {
            const style = getComputedStyle(tile), mark = getComputedStyle(tile, "::before")
            return [ style.backgroundColor, tile.dataset.icon ? mark.backgroundColor : style.color ]
          })
        JS
        assert tiles.many?, "#{name} shows its tiles"
        tiles.each { |tile| assert_equal [ SAGE, GREEN ], tile, "#{name}: a tile is sage with a green mark" }
      end
    end
  end

  private
    def assert_brand_look(page_name, save: true)
      assert_selector "h1"
      assert_selector SAVE if save

      assert_match(/\A"?Redaction"?,/, computed("h1"), "#{page_name}: the H1 is Redaction")
      assert_match(/\A"Atkinson Hyperlegible Next",/, computed("body"), "#{page_name}: the text is Atkinson")
      assert_match(/\A"Atkinson Hyperlegible Next",/, added("h2"), "#{page_name}: an H2 is Atkinson, not Redaction")
      assert_no_match(/JetBrains/, added("code"), "#{page_name}: code is in no JetBrains Mono")
      assert_equal GREEN, page.evaluate_script("getComputedStyle(document.querySelector(#{SAVE.to_json})).backgroundColor"),
        "#{page_name}: Save is the brand green" if save
    end

    def computed(selector) = page.evaluate_script("getComputedStyle(document.querySelector(#{selector.to_json})).fontFamily")

    # The face a heading or code would take here, from an element added to the page and removed again.
    def added(tag)
      page.evaluate_script(<<~JS)
        (() => {
          const element = document.createElement(#{tag.to_json})
          element.textContent = "x"
          document.querySelector("main, body").append(element)
          const face = getComputedStyle(element).fontFamily
          element.remove()
          return face
        })()
      JS
    end
end
