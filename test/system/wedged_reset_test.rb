require "application_system_test_case"

# A browser whose page never empties on Capybara's reset (worker 5) failed every later test in its worker the same way, 33 of them: it
# stayed the worker's browser. Its own test fails, saying so, and it is let go,
# so the next test starts a fresh one.
class WedgedResetTest < ApplicationSystemTestCase
  # Capybara's Selenium driver raises this when about:blank never comes (Capybara::Selenium::Driver#reset!).
  # The first one made is wedged; one made after it is a fresh browser.
  class WedgedDriver < Capybara::Driver::Base
    MADE = []
    attr_reader :quits

    def initialize(*)
      @quits = 0
      MADE << self
    end

    def needs_server? = true
    def visit(*) = nil
    def html = ""
    def find_css(*) = []
    def find_xpath(*) = []
    def save_screenshot(*, **) = nil
    def quit = @quits += 1
    def reset!
      raise Capybara::ExpectationNotMet, "Timed out waiting for Selenium session reset" if equal?(MADE.first)
    end
  end

  Capybara.register_driver(:wedged) { |app| WedgedDriver.new(app) }

  test "a browser whose reset times out fails its test, and is let go, so the next test starts a fresh one" do
    resetting = Class.new(ApplicationSystemTestCase) do
      def self.name = "ResettingTest"

      test("wedges") { visit "/up" }
      test("follows") { visit "/up" }
    end
    Minitest::Runnable.runnables.delete(resetting)
    WedgedDriver::MADE.clear

    # The worker's own browser, the one a reset wedged in run 125323: not one of the extra sessions quit after each test.
    pool = Capybara.send(:session_pool)
    key = "#{ApplicationSystemTestCase.driver.name}:default:#{Capybara.app.object_id}"
    own = pool[key]
    pool[key] = Capybara::Session.new(:wedged, Capybara.app)
    begin
      wedged, following = resetting.new("test_wedges").run, resetting.new("test_follows").run
    ensure
      own ? pool[key] = own : pool.delete(key)
    end

    assert_equal [ "Capybara::ExpectationNotMet: Timed out waiting for Selenium session reset" ], wedged.failures.map { it.message.lines.first.strip },
      "its own test fails, saying so"
    assert following.passed?, "the next test: #{following.failures.map(&:message).inspect}"
    assert_equal 2, WedgedDriver::MADE.size, "the next test has a fresh browser"
    assert_equal 1, WedgedDriver::MADE.first.quits, "the wedged browser is let go"
  end
end
