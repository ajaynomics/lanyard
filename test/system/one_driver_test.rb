require "application_system_test_case"

# Every system test shares the single default :selenium Chrome per worker:
# phone and Hotwire Native tests emulate device metrics, touch and user agent
# via CDP in setup and clear them in teardown, so no extra Chrome is started
# and no emulation leaks into the next desktop test on the same worker.
class OneDriverTest < ApplicationSystemTestCase
  NATIVE_UA = "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 " \
              "Hotwire Native iOS; Turbo Native iOS; bridge-components: []".freeze

  test "a phone/native test followed by a desktop test shares one driver and leaks no emulation" do
    page.visit "/up"
    baseline = snapshot

    phone_state = nil
    native_test = Class.new(ApplicationSystemTestCase) do
      emulate_native_app OneDriverTest::NATIVE_UA
      define_method(:test_emulated) do
        page.visit "/sign_in"
        assert_equal :selenium, Capybara.current_driver
        phone_state = {
          driver: Capybara.current_driver,
          native_attr: has_selector?("html[data-native-app]", visible: :all),
          **OneDriverTest.snapshot(page)
        }
      end
    end

    desktop_state = nil
    desktop_test = Class.new(ApplicationSystemTestCase) do
      define_method(:test_desktop) do
        page.visit "/sign_in"
        assert_equal :selenium, Capybara.current_driver
        desktop_state = {
          driver: Capybara.current_driver,
          native_attr: has_selector?("html[data-native-app]", visible: :all),
          **OneDriverTest.snapshot(page)
        }
      end
    end

    native_result = native_test.new("test_emulated").run
    assert native_result.passed?, native_result.failures.map(&:message).join("\n")

    desktop_result = desktop_test.new("test_desktop").run
    assert desktop_result.passed?, desktop_result.failures.map(&:message).join("\n")

    assert_equal :selenium, phone_state[:driver]
    assert_equal true, phone_state[:coarse], "emulated phone must match (pointer: coarse)"
    assert_equal 390, phone_state[:width]
    assert_equal 3, phone_state[:dpr]
    assert_equal NATIVE_UA, phone_state[:ua]
    assert_equal true, phone_state[:native_attr], "server must see the Hotwire Native user agent"

    assert_equal :selenium, desktop_state[:driver]
    assert_equal false, desktop_state[:coarse], "desktop test after phone test must not see (pointer: coarse)"
    assert_equal baseline[:fine], desktop_state[:fine], "desktop test must see baseline (pointer: fine)"
    assert_equal baseline[:width], desktop_state[:width], "desktop test must see baseline viewport width"
    assert_equal baseline[:dpr], desktop_state[:dpr], "desktop test must see baseline devicePixelRatio"
    assert_equal baseline[:ua], desktop_state[:ua], "desktop test must see baseline desktop user agent"
    assert_equal false, desktop_state[:native_attr], "desktop test must not carry html[data-native-app]"
  end

  test "emulation is cleared even when a phone test fails" do
    page.visit "/up"
    baseline = snapshot

    failing_phone = Class.new(ApplicationSystemTestCase) do
      emulate_native_app OneDriverTest::NATIVE_UA
      define_method(:test_boom) do
        page.visit "/up"
        flunk "boom"
      end
    end

    result = failing_phone.new("test_boom").run
    refute result.passed?

    page.visit "/up"
    after = snapshot
    assert_equal false, after[:coarse]
    assert_equal baseline[:fine], after[:fine]
    assert_equal baseline[:width], after[:width]
    assert_equal baseline[:dpr], after[:dpr]
    assert_equal baseline[:ua], after[:ua]
  end

  test "no extra persistent Selenium drivers are registered in system tests" do
    extra = Dir[Rails.root.join("test/system/**/*_test.rb")].flat_map do |path|
      File.readlines(path).each_with_index.filter_map do |line, index|
        "#{Pathname(path).relative_path_from(Rails.root)}:#{index + 1}" if line.match?(/^  driven_by\s+:selenium\b/)
      end
    end
    assert_empty extra, "system tests must share ApplicationSystemTestCase's single :selenium driver; found extra driven_by :selenium at #{extra.join(', ')}"
  end

  def self.snapshot(page)
    raw = page.evaluate_script(<<~JS)
      ({
        coarse: matchMedia("(pointer: coarse)").matches,
        fine: matchMedia("(pointer: fine)").matches,
        width: innerWidth,
        dpr: devicePixelRatio,
        ua: navigator.userAgent
      })
    JS
    raw.transform_keys(&:to_sym)
  end

  private
    def snapshot = self.class.snapshot(page)
end
