require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# The screen is a websocket to the sidecar (PiDurable::Client#screen). WebMock
# swaps Async::HTTP::Client for a stand-in with no connection pool, which a
# websocket needs; under it the screen died in the request's fiber with a
# NoMethodError rather than failing as an unreachable sidecar does.
class PiDurableScreenTest < ActiveSupport::TestCase
  include AgentTestHelper

  Access = Struct.new(:actor_id, :workspace_id)

  setup { install_sidecar_settings }
  teardown { remove_sidecar_settings }

  test "a screen whose sidecar can't be reached fails as the client's own error, which the relay closes the browser on" do
    assert_raises(DurableAssistants::PiDurable::Client::Error) do
      DurableAssistants::PiDurable::Client.new.screen(Access.new("1", "1"), "12", computer: "c") { flunk "no screen opened" }
    end
  end

  test "a kept computer's screen says keepImage=true to the sidecar, and an unkept one says nothing of it" do
    urls = []
    original = Async::HTTP::Endpoint.method(:parse)
    Async::HTTP::Endpoint.define_singleton_method(:parse) { |url, *| urls << url; raise IOError }
    [ {}, { keep_image: true } ].each do |kept|
      assert_raises(DurableAssistants::PiDurable::Client::Error) do
        DurableAssistants::PiDurable::Client.new.screen(Access.new("1", "1"), "12", computer: "c", **kept) { flunk "no screen opened" }
      end
    end

    assert_equal [ nil, "true" ], urls.map { URI.decode_www_form(URI(it).query).to_h["keepImage"] }
  ensure
    Async::HTTP::Endpoint.define_singleton_method(:parse, original)
  end

  test "a self-serve computer's screen says idleStop=true to the sidecar, so a Sprite it makes sleeps when idle" do
    urls = []
    original = Async::HTTP::Endpoint.method(:parse)
    Async::HTTP::Endpoint.define_singleton_method(:parse) { |url, *| urls << url; raise IOError }
    [ { computer: "c" }, { computer: "c", idle_stop: true }, { computer: nil, idle_stop: true } ].each do |options|
      assert_raises(DurableAssistants::PiDurable::Client::Error) do
        DurableAssistants::PiDurable::Client.new.screen(Access.new("1", "1"), "12", **options) { flunk "no screen opened" }
      end
    end

    assert_equal [ nil, "true", nil ], urls.map { URI.decode_www_form(URI(it).query).to_h["idleStop"] }
  ensure
    Async::HTTP::Endpoint.define_singleton_method(:parse, original)
  end

  test "a computer on a named Sprites service says service= on its screen, and a retained screen never does" do
    urls = []
    original = Async::HTTP::Endpoint.method(:parse)
    Async::HTTP::Endpoint.define_singleton_method(:parse) { |url, *| urls << url; raise IOError }
    [ { computer: "c" }, { computer: "c", service: "example" }, { computer: nil, service: "example" } ].each do |options|
      assert_raises(DurableAssistants::PiDurable::Client::Error) do
        DurableAssistants::PiDurable::Client.new.screen(Access.new("1", "1"), "12", **options) { flunk "no screen opened" }
      end
    end

    assert_equal [ nil, "example", nil ], urls.map { URI.decode_www_form(URI(it).query).to_h["service"] }
  ensure
    Async::HTTP::Endpoint.define_singleton_method(:parse, original)
  end

  test "a boxd computer's screen says platform=boxd to the sidecar; a Sprite's and a retained screen never do" do
    urls = []
    original = Async::HTTP::Endpoint.method(:parse)
    Async::HTTP::Endpoint.define_singleton_method(:parse) { |url, *| urls << url; raise IOError }
    [ { computer: "c" }, { computer: "c", platform: "boxd" }, { computer: nil, platform: "boxd" } ].each do |options|
      assert_raises(DurableAssistants::PiDurable::Client::Error) do
        DurableAssistants::PiDurable::Client.new.screen(Access.new("1", "1"), "12", **options) { flunk "no screen opened" }
      end
    end

    assert_equal [ nil, "boxd", nil ], urls.map { URI.decode_www_form(URI(it).query).to_h["platform"] }
  ensure
    Async::HTTP::Endpoint.define_singleton_method(:parse, original)
  end

  test "a test's websocket never leaves this machine" do
    error = assert_raises(WebMock::NetConnectNotAllowedError) do
      Async::WebSocket::Client.connect(Async::HTTP::Endpoint.parse("http://example.com/screen")) { flunk "connected" }
    end
    assert_match "example.com", error.message
  end
end
