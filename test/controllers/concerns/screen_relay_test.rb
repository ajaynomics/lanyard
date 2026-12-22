require "test_helper"
require "async"
require "async/queue"

class ScreenRelayTest < ActiveSupport::TestCase
  class FakeController
    include ScreenRelay

    attr_accessor :request, :response

    def open_for(conversation, **route, &live)
      open_screen(conversation, **route, &live)
    end

    def relay_for(browser, computer, check_every: ScreenRelay::CHECK_EVERY, &live)
      relay(browser, computer, check_every: check_every, &live)
    end
  end

  test "a sidecar error opening the screen reports to Rails.error and closes the browser socket" do
    browser = Struct.new(:closed) { def close = (self.closed = true) }.new(false)
    conversation = Struct.new(:id) do
      def screen(**) = raise(DurableAssistants::PiDurable::Client::Error.new("unavailable", status: 503))
    end.new(42)

    controller = FakeController.new
    with_fake_websocket(browser) do
      assert_error_reported(DurableAssistants::PiDurable::Client::Error) do
        controller.open_for(conversation)
      end
    end
    assert browser.closed
  end

  test "a missing record opening the screen closes the browser socket without reporting an error" do
    browser = Struct.new(:closed) { def close = (self.closed = true) }.new(false)
    conversation = Struct.new(:id) do
      def screen(**) = raise(ActiveRecord::RecordNotFound)
    end.new(42)

    controller = FakeController.new
    with_fake_websocket(browser) do
      assert_no_error_reported do
        controller.open_for(conversation)
      end
    end
    assert browser.closed
  end

  test "relay closes the browser and stops upstream when its live check turns false" do
    browser_queue = Async::Queue.new
    computer_queue = Async::Queue.new
    browser_closed = false
    upstream_stopped = false

    browser = Object.new
    browser.define_singleton_method(:read) { browser_queue.pop }
    browser.define_singleton_method(:write) { |_| }
    browser.define_singleton_method(:flush) { }
    browser.define_singleton_method(:close) { browser_closed = true }

    computer = Object.new
    computer.define_singleton_method(:read) do
      computer_queue.pop
    ensure
      upstream_stopped = true
    end
    computer.define_singleton_method(:write) { |_| }
    computer.define_singleton_method(:flush) { }

    checks = 0
    FakeController.new.relay_for(browser, computer, check_every: 0.01) do
      checks += 1
      checks < 2
    end

    assert_equal 2, checks
    assert browser_closed
    assert upstream_stopped
  end

  private
    def with_fake_websocket(browser)
      adapter = Async::WebSocket::Adapters::Rails
      adapter.singleton_class.alias_method :__orig_open_for_test, :open
      adapter.define_singleton_method(:open) { |_request, **, &block| block.call(browser) }
      yield
    ensure
      if adapter.singleton_class.method_defined?(:__orig_open_for_test)
        adapter.singleton_class.alias_method :open, :__orig_open_for_test
        adapter.singleton_class.remove_method :__orig_open_for_test
      end
    end
end
