require "application_system_test_case"

# A flash pops over the page at its foot: the page under it never moves, at a
# phone's width or a desktop's.
class FlashOverlayTest < ApplicationSystemTestCase
  emulate_phone

  setup { sign_in_via_ajent }

  test "a flash showing moves nothing on the page, at a phone's width and a desktop's" do
    assert_flash_moves_nothing

    page.driver.browser.execute_cdp("Emulation.setDeviceMetricsOverride", width: 1280, height: 900, deviceScaleFactor: 1, mobile: false)
    wait_until { page.evaluate_script("innerWidth") == 1280 }
    assert_flash_moves_nothing
  end

  private
    def assert_flash_moves_nothing
      visit components_path
      assert_selector "h1"
      before = heading_top
      page.execute_script(<<~JS)
        document.getElementById("flash").innerHTML = document.querySelector(".components__toasts .toasts").innerHTML
      JS

      assert_selector "#flash .flash[role=alert]", visible: true
      assert_equal before, heading_top, "at #{page.evaluate_script("innerWidth")} wide the heading moved when the flash showed"
    end

    def heading_top = page.evaluate_script("document.querySelector('h1').getBoundingClientRect().top + scrollY")
end
