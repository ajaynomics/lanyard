require "application_system_test_case"
require_relative "../test_helpers/agent_test_helper"

# At a phone's width an address too long for one line broke
# wherever it ran out of room, mid-word. It breaks after the @: her name on one line, the domain on the next, and
# nothing scrolls sideways.
class HomeEmailWrapTest < ApplicationSystemTestCase
  include AgentTestHelper
  include ActionView::RecordIdentifier

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the test reads the person it signed in
    @agent.update!(name: "Jane", email_name: "janemarcosplumbingheating")
  end

  teardown do
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "at 390 a long address breaks after the @, never mid-word, and the page doesn't scroll sideways" do
    page.current_window.resize_to(390, 844)
    with_setting(:mail, :domain, "mail.agents.example.com") do
      with_setting(:mail, :smtp_address, "smtp.example.com") do
        visit root_path
        within("##{dom_id(@agent, :home)}") do
          address = find(".home-card__reach span", text: @agent.email_address)
          # Each piece of text, the name with its @ and the domain, sits on one line of its own.
          tops = page.evaluate_script(<<~JS, address)
            [...arguments[0].childNodes].filter(node => node.nodeType === Node.TEXT_NODE).map(node => {
              const range = document.createRange(); range.selectNodeContents(node);
              return [...new Set([...range.getClientRects()].map(r => Math.round(r.top)))] })
          JS
          assert_equal 2, tops.size, "the address is its name with the @, then the domain"
          assert tops.all? { it.size == 1 }, "#{@agent.email_address} breaks mid-word: #{tops.inspect}"
          assert_operator tops.first.first, :<, tops.last.first, "the domain goes on the next line"
        end
        assert_operator page.evaluate_script("document.documentElement.scrollWidth"), :<=, 390
      end
    end
  ensure
    page.current_window.resize_to(1400, 1400)
  end
end
