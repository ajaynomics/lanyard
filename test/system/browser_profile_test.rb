require "application_system_test_case"
require_relative "../test_helpers/system_chrome_binary"

# A form's POST passes through the browser's HTTP cache, in its profile, before
# it is sent. In CI the default place for that profile, /tmp, is on the disk the
# jobs contend for, and a stall there held forms busy past every wait (CI 10253,
# 10256, 10265). /dev/shm must have room for every worker's browser (fail loudly
# if it does not — never skip) and Chrome keeps its profile there.
class BrowserProfileTest < ApplicationSystemTestCase
  test "the browser keeps its profile in /dev/shm, off the disk, and fails loudly if /dev/shm is too small" do
    assert ChromeSharedMemory.room?(workers: WORKERS),
      "/dev/shm (#{ChromeSharedMemory.size / 1.megabyte} MB) has no room for #{WORKERS} workers " \
      "(needs #{ChromeSharedMemory::ENOUGH * WORKERS / 1.megabyte} MB)"

    assert_equal "/dev/shm", File.dirname(page.driver.browser.capabilities.as_json.dig("chrome", "userDataDir").to_s)
  end

  test "driven_by keeps both the /dev/shm ChromeDriver service and the 30-second timeout" do
    assert_equal({ "TMPDIR" => SCRATCH }, page.driver.options[:service]&.env)
    assert_equal 30, page.driver.options[:http_client].read_timeout

    explicit = Class.new(ApplicationSystemTestCase) do
      def self.name = "ExplicitTimeoutProfileTest"
      driven_by :selenium, using: :headless_chrome, screen_size: [ 390, 844 ], options: { name: :explicit_timeout_profile_check, timeout: 7 } do |options|
        options.binary = SystemChromeBinary.find!
        options.add_argument("--no-sandbox")
      end

      test("checks") do
        assert_equal({ "TMPDIR" => SCRATCH }, page.driver.options[:service]&.env)
        assert_equal 7, page.driver.options[:http_client].read_timeout
      end
    end
    Minitest::Runnable.runnables.delete(explicit)

    result = Capybara.using_driver(Capybara.current_driver) { explicit.new("test_checks").run }
    assert result.passed?, result.failures.map(&:message).inspect
  ensure
    Capybara.using_driver(:explicit_timeout_profile_check) { Capybara.current_session.quit } if Capybara.drivers[:explicit_timeout_profile_check]
  end
end
