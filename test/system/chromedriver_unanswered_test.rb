require "application_system_test_case"

# ChromeDriver stopping taking connections partway through a test fails that
# test once loudly (never silently skipping) and lets the browser go so the
# next test starts fresh. PersistentClient keeps its socket open across Ruby
# pauses and bounds open_timeout to match read_timeout. Any other OpenTimeout
# still fails its test as plain Net::OpenTimeout.
class ChromeDriverUnansweredTest < ApplicationSystemTestCase
  # Every command waits out the open timeout to the driver, as Selenium's did on aae80272.
  class UnansweredDriver < Capybara::Driver::Base
    attr_reader :screenshots, :quits

    def initialize(*)
      @screenshots = @quits = 0
    end

    def visit(*) = raise(ChromeDriverUnanswered::Error, "ChromeDriver at 127.0.0.1:9515 did not take the connection")
    def reset! = raise(ChromeDriverUnanswered::Error)
    def save_screenshot(*, **) = @screenshots += 1

    # Capybara drops the driver the second time, once the first quit timed out too.
    def quit
      @quits += 1
      raise ChromeDriverUnanswered::Error if @quits == 1
    end
  end

  Capybara.register_driver(:unanswered) { |app| UnansweredDriver.new(app) }

  test "a test whose ChromeDriver stops taking connections fails loudly once, and its browser is let go" do
    driver = nil
    unanswered = Class.new(ApplicationSystemTestCase) do
      def self.name = "UnansweredTest"

      test "waits" do
        Capybara.current_driver = :unanswered
        driver = page.driver
        visit "/"
      end
    end
    Minitest::Runnable.runnables.delete(unanswered)

    result = Capybara.using_driver(Capybara.current_driver) { unanswered.new("test_waits").run }

    assert_not result.skipped?, "must fail loudly, not skip: #{result.failures.map { "#{it.class}: #{it.message}" }}"
    assert_equal 1, result.failures.size, "failed once, its teardown asking nothing more"
    assert_instance_of Minitest::Assertion, result.failures.first
    assert_match(/ChromeDriver did not take the connection.*127\.0\.0\.1:9515/, result.failures.first.message)
    assert_equal 0, driver.screenshots
    assert_equal 2, driver.quits, "let go, so the next test starts a fresh one"
  end

  test "any other OpenTimeout, to a server that isn't the driver, still fails its test" do
    stub_request(:get, "http://fake.example.test/").to_raise(Net::OpenTimeout)
    reaching = Class.new(ApplicationSystemTestCase) do
      def self.name = "ReachingTest"

      test "reaches" do
        Net::HTTP.get(URI("http://fake.example.test/"))
      end
    end
    Minitest::Runnable.runnables.delete(reaching)

    result = reaching.new("test_reaches").run

    assert_not result.skipped?
    assert_equal [ Net::OpenTimeout ], result.failures.map { it.error.class }
  end

  # Selenium's client, whose every connection waits out its open timeout.
  class UnansweringClient < Selenium::WebDriver::Remote::Http::Default
    private
      def response_for(*) = raise(Net::OpenTimeout)
  end

  test "Selenium's client names an OpenTimeout as ChromeDriver's only for the driver's own host and port" do
    client = UnansweringClient.new
    client.server_url = URI("http://127.0.0.1:1/")

    error = assert_raises(ChromeDriverUnanswered::Error) { client.call(:post, "session", {}) }
    assert_equal "ChromeDriver at 127.0.0.1:1 did not take the connection", error.message
    other = assert_raises(Net::OpenTimeout) { client.send(:request, :get, URI("http://127.0.0.1:2/status"), {}, nil) }
    assert_not_kind_of ChromeDriverUnanswered::Error, other
  end

  test "Selenium's PersistentClient bounds open_timeout to read_timeout and keeps its connection alive past 2s pauses" do
    require "capybara/selenium/patches/persistent_client"
    client = Capybara::Selenium::PersistentClient.new(read_timeout: 30)
    client.server_url = URI("http://127.0.0.1:9515/")

    assert_equal 30, client.open_timeout, "open_timeout should match read_timeout rather than Selenium's 60s default"
    http = client.send(:new_http_client)
    assert_operator http.keep_alive_timeout, :>=, 60,
      "keep_alive_timeout should stay open past Ruby's 2s default so mid-test pauses don't re-dial ChromeDriver"
  end
end
