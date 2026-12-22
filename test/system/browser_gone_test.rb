require "application_system_test_case"
require_relative "../test_helpers/system_chrome_binary"

# A Chrome that dies partway through a test (Selenium: invalid session id), or
# stops answering (nothing within its driver's timeout), answers nothing again
# (#764). Its test fails once, saying which and the host's load, and the browser
# is let go at once, asked nothing more: the next test starts a fresh one. A real
# Chrome here, killed or frozen by the profile only its session has, on a driver
# of its own. Each waits for its driver's answer up to the suite's one bound, 30
# seconds: a shorter one gave up on live, loaded browsers (load average 75, #1350).
class BrowserGoneTest < ApplicationSystemTestCase
  # What was asked of a browser after it stopped answering, until the next
  # test's new session, and whether each was answered or waited out.
  FROZEN = { armed: false, asked: [] }
  # The profile of each test's Chrome, which is its own.
  PROFILES = []

  module RecordsWhatIsAsked
    private
      def request(verb, url, *)
        FROZEN[:armed] &&= !(verb == :post && url.path == "/session")
        return super unless FROZEN[:armed]
        asked = [ verb, url.path.sub(%r{\A/session/[^/]+}, "") ]
        super.tap { FROZEN[:asked] << [ *asked, :answered ] }
      rescue Net::ReadTimeout
        FROZEN[:asked] << [ *asked, :waited_out ] if asked
        raise
      end
  end
  Selenium::WebDriver::Remote::Http::Default.prepend(RecordsWhatIsAsked)

  def self.signal_chrome(signal, session)
    profile = session.driver.browser.capabilities["chrome"]&.fetch("userDataDir", nil) or raise "Chrome gave no profile"
    system("pkill", "-#{signal}", "-f", "--", Regexp.escape(profile)) or raise "no Chrome of #{profile} to #{signal}"
  end

  def browser_tests(&tests)
    Class.new(ApplicationSystemTestCase) do
      def self.name = "BrowserGoneInnerTest"
      driven_by :selenium, using: :headless_chrome, screen_size: [ 800, 600 ], options: { name: :browser_gone } do |options|
        options.binary = SystemChromeBinary.find!
        options.add_argument("--no-sandbox")
      end

      test("next") { visit "/up"; assert_equal "/up", URI(current_url).path }
      # Inner tests check whether BrowserGone itself quit :browser_gone; the outer
      # BrowserGoneTest's after_teardown still runs quit_extra_sessions to clean it up.
      private def quit_extra_sessions = nil
      class_eval(&tests)
    end.tap { Minitest::Runnable.runnables.delete(it) }
  end

  def run_in_order(tests, *names) = Capybara.using_driver(Capybara.current_driver) { names.map { tests.new("test_#{it}").run } }

  # Chromedriver says "chrome not reachable" of a Chrome it lost; any other unknown error is the test's own.
  class SaysUnknown < Capybara::Driver::Base
    QUITS = []
    def initialize(app, said) = @said = said
    def visit(*) = raise(Selenium::WebDriver::Error::UnknownError, @said)
    def reset! = nil
    def quit = QUITS << @said
  end
  Capybara.register_driver(:not_reachable) { SaysUnknown.new(it, "unknown error: chrome not reachable") }
  Capybara.register_driver(:other_unknown) { SaysUnknown.new(it, "unknown error: cannot determine loading status") }

  test "only an unknown error that says Chrome is not reachable counts as the browser gone" do
    tests = Class.new(ApplicationSystemTestCase) do
      def self.name = "SaysUnknownTest"
      %i[ not_reachable other_unknown ].each { |driver| test(driver.to_s) { Capybara.current_driver = driver; visit "/" } }
      private def quit_extra_sessions = nil
    end
    Minitest::Runnable.runnables.delete(tests)
    SaysUnknown::QUITS.clear

    gone, other = run_in_order(tests, :not_reachable, :other_unknown)

    assert_match(/\AThe browser went away: Selenium::WebDriver::Error::UnknownError: unknown error: chrome not reachable \(load average [\d. ]+\)\z/, gone.failures.sole.message)
    assert_equal Selenium::WebDriver::Error::UnknownError, other.failures.first.error.class, "raised as it came"
    assert other.failures.none? { it.message.start_with?("The browser went away") }
    assert_equal [ "unknown error: chrome not reachable" ], SaysUnknown::QUITS, "only the lost one is let go"
  end

  test "a read timeout that isn't the browser's is the test's own, and its browser goes on" do
    tests = browser_tests do
      test "times_out" do
        visit "/up"
        PROFILES << page.driver.browser.capabilities["chrome"]["userDataDir"]
        raise Net::ReadTimeout, "a service the test stands in for gave no answer"
      end
      test "same" do
        visit "/up"
        assert_equal "/up", URI(current_url).path
        PROFILES << page.driver.browser.capabilities["chrome"]["userDataDir"]
      end
    end
    PROFILES.clear

    times_out, same = Capybara.using_driver(Capybara.current_driver) { %i[ times_out same ].map { tests.new("test_#{it}").run } }

    assert_equal [ Net::ReadTimeout ], times_out.failures.map { it.error.class }, "raised as it came"
    assert_includes times_out.failures.sole.message, "a service the test stands in for gave no answer"
    assert same.passed?, same.failures.map(&:message).inspect
    assert_equal 1, PROFILES.uniq.size, "the same Chrome: #{PROFILES.inspect}"
  end

  test "a Chrome that dies partway through a test fails it once, saying so, and the next test starts a fresh one" do
    tests = browser_tests do
      test "dies" do
        visit "/up"
        BrowserGoneTest.signal_chrome("KILL", page)
        visit "/up"
      end
    end

    dies, after = run_in_order(tests, :dies, :next)

    assert_equal 1, dies.failures.size, dies.failures.map { "#{it.class}: #{it.message.lines.first}" }.inspect
    assert_match(/\AThe browser went away: Selenium::WebDriver::Error::InvalidSessionIdError: invalid session id\b.* \(load average [\d. ]+\)\z/,
      dies.failures.sole.message)
    assert after.passed?, "the next test's browser: #{after.failures.map(&:message).inspect}"
  end

  # Under load (load average 75 in CI, #1350) a live Chrome answers late. Here it
  # is paused for 4 seconds and goes on: its test waits for the answer and passes.
  LATE = []
  test "a Chrome that answers late, past 3 seconds, is waited for, and its test passes" do
    tests = browser_tests do
      test "late" do
        visit "/up"
        profile = page.driver.browser.capabilities["chrome"]["userDataDir"]
        BrowserGoneTest.signal_chrome("STOP", page)
        waking = Thread.new { sleep 4; system("pkill", "-CONT", "-f", "--", Regexp.escape(profile)) }
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        visit "/up"
        LATE << Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        assert_equal "/up", URI(current_url).path
      ensure
        waking&.join
      end
    end
    LATE.clear

    late, after = run_in_order(tests, :late, :next)

    assert late.passed?, late.failures.map(&:message).inspect
    assert_operator LATE.sole, :>, 3, "the answer came after 3 seconds"
    assert after.passed?, "the next test's browser: #{after.failures.map(&:message).inspect}"
  end

  test "a Chrome that stops answering fails its test once, saying so, is asked nothing more, and the next test starts a fresh one" do
    tests = browser_tests do
      test "freezes" do
        visit "/up"
        BrowserGoneTest.signal_chrome("STOP", page)
        FROZEN[:armed] = true
        visit "/up"
      end
    end
    FROZEN[:asked].clear

    freezes, after = run_in_order(tests, :freezes, :next)

    assert_equal 1, freezes.failures.size, freezes.failures.map { "#{it.class}: #{it.message.lines.first}" }.inspect
    assert_match(/\AThe browser stopped answering: BrowserGone::Unanswered: ChromeDriver at [\d.]+:\d+ gave no answer within 30 s \(load average [\d. ]+\)\z/,
      freezes.failures.sole.message)
    assert_equal [ [ :post, "/url", :waited_out ], [ :delete, "", :answered ] ], FROZEN[:asked], "the visit that waited, then its session's end, answered at once"
    assert after.passed?, "the next test's browser: #{after.failures.map(&:message).inspect}"
  ensure
    FROZEN[:armed] = false
  end

  MID_TEST_STARTS = []
  Capybara.register_driver(:mid_test_unreachable) do
    MID_TEST_STARTS << :unreachable
    raise Selenium::WebDriver::Error::SessionNotCreatedError, "session not created\nfrom chrome not reachable\n  (Session info: chrome=146.0)"
  end
  Capybara.register_driver(:mid_test_unanswered) do
    MID_TEST_STARTS << :unanswered
    raise BrowserGone::Unanswered, "ChromeDriver at 127.0.0.1:9515 gave no answer within 30 s"
  end

  test "a browser that fails to start mid-test fails once, naming the cause, and is never started again in cleanup" do
    MID_TEST_STARTS.clear
    tests = Class.new(ApplicationSystemTestCase) do
      def self.name = "MidTestStartFailsTest"
      test("unreachable") { Capybara.current_driver = :mid_test_unreachable; visit "/up" }
      test("unanswered") { Capybara.current_driver = :mid_test_unanswered; visit "/up" }
    end
    Minitest::Runnable.runnables.delete(tests)

    unreachable, unanswered = run_in_order(tests, :unreachable, :unanswered)

    assert_equal 1, unreachable.failures.size, unreachable.failures.map { "#{it.class}: #{it.message.lines.first}" }.inspect
    assert_match(/\AThe browser went away: Selenium::WebDriver::Error::SessionNotCreatedError: session not created: from chrome not reachable \(load average [\d. ]+\)\z/,
      unreachable.failures.sole.message)
    assert_equal 1, unanswered.failures.size, unanswered.failures.map { "#{it.class}: #{it.message.lines.first}" }.inspect
    assert_match(/\AThe browser stopped answering: BrowserGone::Unanswered: ChromeDriver at 127\.0\.0\.1:9515 gave no answer within 30 s \(load average [\d. ]+\)\z/,
      unanswered.failures.sole.message)
    assert_equal %i[ unreachable unanswered ], MID_TEST_STARTS, "each driver was started once, not again by stop_chrome or quit_browser"
  end
end
