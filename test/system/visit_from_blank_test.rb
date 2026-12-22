require "application_system_test_case"

# Under heavy CI load, ChromeDriver's POST /url on a fresh session (data:,) or
# a reset session (about:blank) can return before Chrome commits the navigation
# Blank pages have
# readyState=complete and no importmap, so ActOnSettledPage.wait returned at once.
# visit must wait for the browser to leave the blank placeholder before settling.
class VisitFromBlankTest < ApplicationSystemTestCase
  class LateCommitDriver < Capybara::Selenium::Driver
    attr_reader :settled_urls

    def initialize(initial_url:, blank_reads: 2)
      @initial_url = initial_url
      @current = initial_url
      @blank_reads = blank_reads
      @reads = 0
      @target = nil
      @settled_urls = []
    end

    def needs_server? = false
    def visit(url) = @target = url

    def current_url
      @reads += 1
      @current = @reads <= @blank_reads ? @initial_url : @target
    end

    def evaluate_script(*)
      @settled_urls << @current
      []
    end

    def reset! = nil
    def quit = nil
  end

  BLANK_URLS = {
    late_commit_empty: "",
    late_commit_data: "data:,",
    late_commit_about_blank: "about:blank"
  }.freeze

  BLANK_URLS.each do |driver_name, initial_url|
    Capybara.register_driver(driver_name) { LateCommitDriver.new(initial_url:, blank_reads: 2) }
  end
  Capybara.register_driver(:stuck_blank) { LateCommitDriver.new(initial_url: "data:,", blank_reads: Float::INFINITY) }

  test "visit waits until a browser leaves empty, data:, or about:blank before settling and returning" do
    BLANK_URLS.each do |driver_name, initial_url|
      session = Capybara::Session.new(driver_name)

      session.visit("http://127.0.0.1/up")

      assert_equal "/up", URI(session.current_url).path, "visit from #{initial_url.inspect} must not return on the blank page"
      assert_equal [ "http://127.0.0.1/up" ], session.driver.settled_urls,
        "ActOnSettledPage.wait must settle the committed page, not #{initial_url.inspect}"
    end
  end

  test "visit fails loudly when a browser never leaves data:," do
    session = Capybara::Session.new(:stuck_blank)

    error = Capybara.using_wait_time(0.1) do
      assert_raises(Capybara::ExpectationNotMet) { session.visit("http://127.0.0.1/up") }
    end

    assert_includes error.message, "data:,"
  end

  test "explicit visits to about:blank and data:, and go_back onto about:blank still return cleanly" do
    visit "about:blank"
    assert_equal "about:blank", current_url

    visit "data:,"
    assert_equal "data:,", current_url

    visit "about:blank"
    visit "/up"
    assert_equal "/up", URI(current_url).path
    page.go_back
    assert_equal "about:blank", current_url
  end
end
