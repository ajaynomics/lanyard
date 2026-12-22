require "test_helper"
require_relative "test_helpers/capybara_server_boot"

# Capybara::Server#boot polls responsive? for up to 60 seconds while Falcon
# binds its loopback port. A transient Net::OpenTimeout on a probe must return
# false (like Net::ReadTimeout and SystemCallError) with a short open_timeout
# so boot retries instead of blowing up test setup (e.g. ConnectorsTest:20).
class CapybaraServerBootTest < ActiveSupport::TestCase
  test "Capybara::Server#responsive? treats Net::OpenTimeout as not yet ready so boot retries" do
    app = ->(_env) { [ 200, {}, [ "ok" ] ] }
    server = Capybara::Server.new(app)
    attempts = 0
    checker = Object.new
    checker.define_singleton_method(:request) do
      attempts += 1
      raise Net::OpenTimeout, "Failed to open TCP connection to 127.0.0.1:#{server.port}" if attempts == 1
      Net::HTTPOK.new("1.1", "200", "OK").tap do
        it.instance_variable_set(:@body, app.object_id.to_s)
        it.instance_variable_set(:@read, true)
      end
    end
    server.instance_variable_set(:@checker, checker)

    assert_not server.responsive?, "a Net::OpenTimeout probe should report not yet responsive instead of raising"
    assert server.responsive?, "the next probe succeeds once the server accepts"
    assert_equal 2, attempts
  end

  test "Capybara::Server::Checker bounds open_timeout so a stalled probe fails quickly and retries" do
    checker = Capybara::Server::Checker.new("127.0.0.1", 1)
    seen_options = nil
    original_start = Net::HTTP.method(:start)
    Net::HTTP.define_singleton_method(:start) do |_host, _port, options = {}, &_block|
      seen_options = options
      Net::HTTPOK.new("1.1", "200", "OK")
    end
    begin
      checker.request { |_| }
    ensure
      Net::HTTP.define_singleton_method(:start, original_start)
    end

    assert_equal 2, seen_options[:open_timeout], "expected open_timeout: 2 on Capybara::Server::Checker, got #{seen_options.inspect}"
    assert_equal 2, seen_options[:read_timeout]
  end
end
