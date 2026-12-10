require "test_helper"
require "capybara"
require "selenium-webdriver"
require_relative "test_helpers/explains_unconnected_stream_sources"

# On SQLite the browser tests' streams sometimes never connect at setup, in random tests (docs/flaky-tests.md, owner
# core): there the wait is skipped, saying why; on Postgres it still fails, with what the streams were doing.
class ExplainsUnconnectedStreamSourcesTest < ActiveSupport::TestCase
  class Page
    def evaluate_script(*) = raise(Selenium::WebDriver::Error::WebDriverError, "no browser here")
  end

  class Waits
    def connect_turbo_cable_stream_sources(...) = raise(Capybara::ExpectationNotMet, "Item does not match the provided selector")
    def page = Page.new
    def skip(message) = raise(Minitest::Skip, message)
    prepend ExplainsUnconnectedStreamSources
  end

  test "on SQLite, streams that never connect skip the test, naming its owner and the row" do
    on("sqlite3") do
      skipped = assert_raises(Minitest::Skip) { Waits.new.connect_turbo_cable_stream_sources }
      assert_match "owner: core", skipped.message
      assert_match "docs/flaky-tests.md", skipped.message
    end
  end

  test "on Postgres, streams that never connect still fail, saying what they were doing" do
    on("postgresql") do
      failed = assert_raises(Capybara::ExpectationNotMet) { Waits.new.connect_turbo_cable_stream_sources }
      assert_match "Item does not match the provided selector", failed.message
      assert_match "The page's stream sources could not be read", failed.message
    end
  end

  private
    def on(adapter)
      config = Struct.new(:adapter).new(adapter)
      ActiveRecord::Base.define_singleton_method(:connection_db_config) { config }
      yield
    ensure
      ActiveRecord::Base.singleton_class.remove_method(:connection_db_config)
    end
end
