require "application_system_test_case"

# When a page never settles, the check fails saying what held it: each busy element by tag, id and the address it
# waits on, and each frame still loading, so a failed run names its cause.
class SettleCheckTest < ApplicationSystemTestCase
  test "a busy form, a busy page and a frame that never answers are each named when the wait runs out" do
    visit sign_in_path
    page.execute_script(<<~JS)
      const form = Object.assign(document.createElement("form"), { id: "stuck_form", action: "/stuck" })
      form.setAttribute("aria-busy", "true")
      const frame = Object.assign(document.createElement("turbo-frame"), { id: "stuck_frame" })
      frame.setAttribute("src", "/never")
      frame.setAttribute("disabled", "")
      document.body.append(form, frame)
      frame.dispatchEvent(new CustomEvent("turbo:before-fetch-request", { bubbles: true }))
      document.documentElement.setAttribute("aria-busy", "true")
    JS

    errors = Capybara.using_wait_time(0.5) do
      [ ActOnSettledPage::UNSETTLED, ActOnSettledPage::ANSWERED, ActOnSettledPage::DRAWN ].map do |script|
        assert_raises(Capybara::ExpectationNotMet) { ActOnSettledPage.wait(page, script) }.message
      end
    end

    unsettled, answered, drawn = errors
    assert_includes unsettled, "html[aria-busy]"
    assert_includes unsettled, "form#stuck_form (action /stuck)"
    assert_includes answered, "form#stuck_form (action /stuck)"
    assert_includes drawn, "turbo-frame#stuck_frame (src /never)"
  ensure
    page.execute_script(%(document.documentElement.removeAttribute("aria-busy"); document.querySelectorAll("#stuck_form, #stuck_frame").forEach(it => it.remove())))
  end
end
