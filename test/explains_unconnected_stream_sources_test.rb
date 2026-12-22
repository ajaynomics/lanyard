require "test_helper"
require "capybara"
require "selenium-webdriver"
require_relative "test_helpers/explains_unconnected_stream_sources"

# When a page's cable or stream source still fails to connect, the wait fails
# loudly with what every stream source and its cable were doing (#1022, #1082).
class ExplainsUnconnectedStreamSourcesTest < ActiveSupport::TestCase
  class Page
    def initialize(sources) = @sources = sources

    def evaluate_script(script)
      raise Selenium::WebDriver::Error::WebDriverError, "no browser here" if @sources.nil?

      script == "performance.now()" ? 10_000.0 : @sources
    end
  end

  class Waits
    def initialize(sources) = @sources = sources
    def connect_turbo_cable_stream_sources(...) = raise(Capybara::ExpectationNotMet, "Item does not match the provided selector")
    def page = Page.new(@sources)
    prepend ExplainsUnconnectedStreamSources
  end

  test "a cable that never opened fails loudly, naming the connecting cable" do
    failed = assert_raises(Capybara::ExpectationNotMet) { wait(source(cable: "connecting"), source(connected: true, cable: "open")) }
    assert_match "Item does not match the provided selector", failed.message
    assert_match "cable connecting", failed.message
  end

  test "a stream refused on an open cable still fails" do
    failed = assert_raises(Capybara::ExpectationNotMet) { wait(source(subscription: "rejected or removed", cable: "open")) }
    assert_match "subscription rejected or removed, cable open", failed.message
  end

  test "one stream on a connecting cable beside one refused on an open cable still fails" do
    assert_raises(Capybara::ExpectationNotMet) { wait(source(cable: "connecting"), source(subscription: "rejected or removed", cable: "open")) }
  end

  test "streams that can't be read still fail, saying so" do
    failed = assert_raises(Capybara::ExpectationNotMet) { Waits.new(nil).connect_turbo_cable_stream_sources }
    assert_match "Item does not match the provided selector", failed.message
    assert_match "The page's stream sources could not be read", failed.message
  end

  private
    def wait(*sources) = Waits.new(sources).connect_turbo_cable_stream_sources

    def source(connected: false, subscription: "not awaiting confirmation", cable:)
      { "connected" => connected, "channel" => "Turbo::StreamsChannel", "signedStreamName" => "unsigned", "subscription" => subscription, "cable" => cable }
    end
end
