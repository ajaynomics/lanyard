require "application_system_test_case"
require_relative "../test_helpers/system_chrome_binary"

# Capybara keeps every session in its pool until the worker exits, each with its
# own chromedriver and Chrome. With five named drivers (:selenium, :phone,
# :phone_still, :native_app, :native_overflow) and named sessions (using_session),
# four workers held 18-24 Chromes at once and hit the 4096-pid container cap.
# Non-default drivers and named sessions are quit and dropped when their test
# finishes; only the worker's default browser stays warm across tests.
class SystemSessionsTest < ApplicationSystemTestCase
  test "a test using a non-default driver quits and drops it from the session pool in teardown" do
    extra = Class.new(ApplicationSystemTestCase) do
      def self.name = "NonDefaultDriverTest"
      driven_by :selenium, using: :headless_chrome, screen_size: [ 390, 844 ], options: { name: :extra_phone, timeout: 30 } do |options|
        options.binary = SystemChromeBinary.find!
        options.add_argument("--no-sandbox")
        ChromeSharedMemory.arguments(workers: WORKERS).each { options.add_argument(it) }
      end

      test "runs on its own driver" do
        visit "/up"
        assert_current_path "/up"
      end
    end
    Minitest::Runnable.runnables.delete(extra)

    default_session = Capybara.current_session
    default_driver = default_session.driver
    before_chromedrivers = worker_chromedrivers

    result = Capybara.using_driver(Capybara.current_driver) { extra.new("test_runs_on_its_own_driver").run }

    assert_empty result.failures, result.failures.map(&:message).join("\n")
    assert_equal [ default_session ], Capybara.send(:session_pool).values,
      "only the worker's default session may remain in Capybara's session pool"
    assert_same default_driver, default_session.driver, "the worker's default driver stays warm"
    assert_equal before_chromedrivers, worker_chromedrivers,
      "chromedriver spawned for the non-default driver must not outlive its test"
  end

  test "a test using a named session keeps it across blocks and quits and drops it in teardown" do
    first_driver = second_driver = nil
    named = Class.new(ApplicationSystemTestCase) do
      def self.name = "NamedSessionTest"

      test "re-enters a named session" do
        using_session(:other) do
          first_driver = page.driver
          visit "/up"
        end
        using_session(:other) do
          second_driver = page.driver
        end
        assert_same first_driver, second_driver
      end
    end
    Minitest::Runnable.runnables.delete(named)

    default_session = Capybara.current_session
    default_driver = default_session.driver
    before_chromedrivers = worker_chromedrivers

    result = Capybara.using_driver(Capybara.current_driver) { named.new("test_re-enters_a_named_session").run }

    assert_empty result.failures, result.failures.map(&:message).join("\n")
    assert_same first_driver, second_driver, "the same named session stays alive within one test"
    assert_equal [ default_session ], Capybara.send(:session_pool).values,
      "named session must be dropped from Capybara's session pool after its test"
    assert_same default_driver, default_session.driver, "the worker's default driver stays warm"
    assert_equal before_chromedrivers, worker_chromedrivers,
      "chromedriver spawned for the named session must not outlive its test"
  end

  private
    def worker_chromedrivers
      Dir["/proc/[0-9]*/status"].filter_map do |status_path|
        pid = status_path.split("/")[2].to_i
        status = File.read(status_path)
        name = status[/^Name:\s+(.+)$/, 1]
        ppid = status[/^PPid:\s+(\d+)$/, 1].to_i
        pid if ppid == Process.pid && name == "chromedriver"
      rescue Errno::ENOENT, Errno::ESRCH
        nil
      end.sort
    end
end
