require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# When the cell number is missing on /sign_up/edit and the
# user submits from the bottom, the card says "Enter your cell number." under it,
# and the sticky top bar (.app-header) must not hide the input or its message,
# on desktop or on a phone.
class SignUpInvalidScrollTest < ApplicationSystemTestCase
  include AgentTestHelper, VoipmsTestHelper

  setup do
    install_sidecar_settings
    install_voipms_settings
    stub_voipms
  end

  teardown do
    remove_voipms_settings
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "missing cell scrolls into view below the sticky top bar on a phone" do
    assert_missing_cell_visible_after_submit(390, 667, subject: "5b-scroll-phone", email: "scroll-phone@example.com")
  end

  test "missing cell scrolls into view below the sticky top bar on desktop" do
    assert_missing_cell_visible_after_submit(1280, 720, subject: "5b-scroll-desk", email: "scroll-desk@example.com")
  end

  private
    def assert_missing_cell_visible_after_submit(width, height, subject:, email:)
      page.current_window.resize_to(width, height)

      with_setting(:app, :sign_up_card, true) do
        sign_in_via_ajent(subject:, email:, name: "Scroll Example", ordinary: false)
        wait_for_settled_turbo

        check "sign_up_emergency_notice"
        check "sign_up_terms"
        page.execute_script("window.scrollTo(0, document.body.scrollHeight)")
        click_on "Continue"

        rect = page.evaluate_script(<<~JS)
          (() => {
            const input = document.getElementById("sign_up_number");
            const header = document.querySelector(".app-header");
            const ir = input.getBoundingClientRect();
            const hr = header ? header.getBoundingClientRect() : { bottom: 0 };
            return {
              inputTop: ir.top,
              inputBottom: ir.bottom,
              headerBottom: hr.bottom,
              viewportHeight: window.innerHeight,
              valid: input.validity.valid
            };
          })()
        JS

        assert_equal false, rect["valid"], "native validation must catch the missing cell number"
        assert_operator rect["inputTop"], :>=, rect["headerBottom"] + 8,
          "cell input (top=#{rect['inputTop']}) must sit clearly below sticky .app-header (bottom=#{rect['headerBottom']})"
        assert_operator rect["inputBottom"], :<=, rect["viewportHeight"],
          "cell input (bottom=#{rect['inputBottom']}) must sit inside the viewport (#{rect['viewportHeight']})"
      end
    end
end
