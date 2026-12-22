require "application_system_test_case"
require_relative "../test_helpers/system_chrome_binary"

# A browser that stops answering costs the test it hung in, not the run. In
# CI run 8303 Chrome stopped answering partway through the suite; every later
# test then waited out the driver's timeout on each command, its failure
# screenshot included, and the job sat silent until it was killed.
class HungBrowserTest < ApplicationSystemTestCase
  # Every command waits out the driver's timeout, as Selenium's did, and fails.
  class HungDriver < Capybara::Driver::Base
    attr_reader :screenshots, :quits

    def initialize(*)
      @screenshots = @quits = 0
    end

    def visit(*) = raise(BrowserGone::Unanswered)
    def reset! = raise(BrowserGone::Unanswered)
    def save_screenshot(*, **) = @screenshots += 1
    def quit = @quits += 1
  end

  Capybara.register_driver(:hung) { |app| HungDriver.new(app) }

  test "a hung browser is quit after its test, so the next test starts a fresh one" do
    driver = nil
    hanging = Class.new(ApplicationSystemTestCase) do
      def self.name = "HangingTest"

      test "hangs" do
        Capybara.current_driver = :hung
        driver = page.driver
        visit "/"
      end
    end
    Minitest::Runnable.runnables.delete(hanging)

    # Back on this test's own browser afterwards.
    result = Capybara.using_driver(Capybara.current_driver) { hanging.new("test_hangs").run }

    assert_equal [ "The browser stopped answering: BrowserGone::Unanswered" ], result.failures.map { it.message[/\AThe browser stopped answering: BrowserGone::Unanswered/] },
      "the test fails once, saying so, and its teardown asks nothing more"
    assert_equal 0, driver.screenshots, "a failure screenshot would wait out the timeout again"
    assert_equal 1, driver.quits, "the hung browser is let go"
  end

  # A Chrome that answered the test, then stopped as its page was left: each
  # command after that waits out the driver's timeout.
  class StoppedChrome < Capybara::Selenium::Driver
    Waits = Struct.new(:count, :quits)
    WAITS = Waits.new(0, 0)

    def initialize(*) = nil
    def execute_script(*) = nil
    def browser = self
    def navigate = self
    def to(*) = wait
    def reset! = wait
    def quit = WAITS.quits += 1

    private
      def wait
        WAITS.count += 1
        raise BrowserGone::Unanswered
      end
  end

  Capybara.register_driver(:stopped) { |app| StoppedChrome.new(app) }

  test "a browser that stops answering as its page is left costs one wait, and is let go" do
    stopping = Class.new(ApplicationSystemTestCase) do
      def self.name = "StoppingTest"

      test "stops" do
        Capybara.current_driver = :stopped
        assert_nil page.execute_script("document.title"), "it answered this command"
      end
    end
    Minitest::Runnable.runnables.delete(stopping)
    StoppedChrome::WAITS.count = StoppedChrome::WAITS.quits = 0

    result = Capybara.using_driver(Capybara.current_driver) { stopping.new("test_stops").run }

    assert_equal [ "The browser stopped answering: BrowserGone::Unanswered" ], result.failures.map { it.message[/\AThe browser stopped answering: BrowserGone::Unanswered/] },
      "its teardown fails, once, saying so"
    assert_equal 1, StoppedChrome::WAITS.count, "one wait, not one more in Capybara's reset"
    assert_equal 1, StoppedChrome::WAITS.quits, "the stopped browser is let go"
  end

  # A Chrome that does not start: making the driver opens its window, which
  # waits out the timeout (CI under load, #1025), or its driver never takes
  # the connection (the phone test's Chrome, #1071).
  STARTS = []
  { never_starts: Net::ReadTimeout, never_connects: Net::OpenTimeout }.each do |driver, error|
    Capybara.register_driver(driver) { STARTS << it; raise error }

    test "a browser that never starts (#{error}) fails its test once, by name, and is not asked for again" do
      starting = Class.new(ApplicationSystemTestCase) do
        def self.name = "StartingTest"
        driven_by driver

        test("starts") { flunk "the test ran without a browser" }
      end
      Minitest::Runnable.runnables.delete(starting)
      STARTS.clear

      result = Capybara.using_driver(Capybara.current_driver) { starting.new("test_starts").run }

      assert_equal [ "Chrome did not start: #{error}" ], result.failures.map { it.message[/\AChrome did not start: #{error}/] }
      assert_equal 1, STARTS.size, "one wait for Chrome, not one more in teardown, the screenshot or the reset"
    end
  end

  test "the browser is given 30 seconds to answer a command, not Selenium's two minutes" do
    visit "/up"

    assert_equal 30, page.driver.options[:http_client].read_timeout
  end

  test "a subclass's own Selenium driver defaults to 30 seconds too, while keeping an explicit timeout" do
    defaulted = Class.new(ApplicationSystemTestCase) do
      def self.name = "DefaultedTimeoutTest"
      driven_by :selenium, using: :headless_chrome, screen_size: [ 390, 844 ], options: { name: :defaulted_timeout_check } do |options|
        options.binary = SystemChromeBinary.find!
        options.add_argument("--no-sandbox")
      end

      test("checks") { assert_equal 30, page.driver.options[:http_client].read_timeout }
    end
    explicit = Class.new(ApplicationSystemTestCase) do
      def self.name = "ExplicitTimeoutTest"
      driven_by :selenium, using: :headless_chrome, screen_size: [ 390, 844 ], options: { name: :explicit_timeout_check, timeout: 7 } do |options|
        options.binary = SystemChromeBinary.find!
        options.add_argument("--no-sandbox")
      end

      test("checks") { assert_equal 7, page.driver.options[:http_client].read_timeout }
    end
    [ defaulted, explicit ].each { Minitest::Runnable.runnables.delete(it) }

    defaulted_result, explicit_result = Capybara.using_driver(Capybara.current_driver) do
      [ defaulted.new("test_checks").run, explicit.new("test_checks").run ]
    end

    assert defaulted_result.passed?, defaulted_result.failures.map(&:message).inspect
    assert explicit_result.passed?, explicit_result.failures.map(&:message).inspect
  ensure
    %i[ defaulted_timeout_check explicit_timeout_check ].each do |name|
      Capybara.using_driver(name) { Capybara.current_session.quit } if Capybara.drivers[name]
    end
  end
end
