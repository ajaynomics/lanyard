require "application_system_test_case"

# A Chrome that can't be started, for any reason Selenium gives, fails its
# test once, saying so with the cause and the host's load, and nothing after
# asks for it again: Capybara keeps no session whose driver failed, so each
# ask would start another Chrome (#764, #1025).
class ChromeStartFailsTest < ApplicationSystemTestCase
  STARTS = []

  Capybara.register_driver(:unreachable) do
    STARTS << Time.current
    raise Selenium::WebDriver::Error::UnknownError, "unknown error: chrome not reachable\n  (Session info: chrome=146.0)"
  end

  Capybara.register_driver(:session_not_created) do
    STARTS << Time.current
    raise Selenium::WebDriver::Error::SessionNotCreatedError, "session not created\nfrom chrome not reachable\n  (Session info: chrome=146.0)"
  end

  test "a Chrome that isn't reachable as it starts fails the test once, naming the cause, and isn't started again" do
    STARTS.clear
    unreachable = Class.new(ApplicationSystemTestCase) do
      def self.name = "UnreachableTest"
      driven_by :unreachable

      test("runs") { flunk "never reached: the browser didn't start" }
    end
    Minitest::Runnable.runnables.delete(unreachable)

    result = Capybara.using_driver(Capybara.current_driver) { unreachable.new("test_runs").run }

    assert_equal 1, result.failures.size, result.failures.map { "#{it.class}: #{it.message.lines.first}" }.inspect
    assert_match(/\AChrome did not start: Selenium::WebDriver::Error::UnknownError: unknown error: chrome not reachable \(load average [\d. ]+\)\z/,
      result.failures.sole.message)
    assert_equal 1, STARTS.size, "started once, and not again by its teardown"
  end

  test "a SessionNotCreatedError at startup keeps the cause line (from chrome not reachable) and drops session info" do
    STARTS.clear
    failing = Class.new(ApplicationSystemTestCase) do
      def self.name = "SessionNotCreatedTest"
      driven_by :session_not_created

      test("runs") { flunk "never reached: the browser didn't start" }
    end
    Minitest::Runnable.runnables.delete(failing)

    result = Capybara.using_driver(Capybara.current_driver) { failing.new("test_runs").run }

    assert_equal 1, result.failures.size, result.failures.map { "#{it.class}: #{it.message.lines.first}" }.inspect
    assert_match(/\AChrome did not start: Selenium::WebDriver::Error::SessionNotCreatedError: session not created: from chrome not reachable \(load average [\d. ]+\)\z/,
      result.failures.sole.message)
    assert_equal 1, STARTS.size, "started once, and not again by its teardown"
  end
end
