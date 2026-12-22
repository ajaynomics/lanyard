require "test_helper"

class TelegramTest < ActiveSupport::TestCase
  TOKEN = "123456:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA".freeze

  test "non-JSON response reports JSON::ParserError without quoting raw body and raises Telegram::Unknown" do
    stub_request(:post, "https://#{DurableAssistants::Telegram::HOST}/bot#{TOKEN}/getMe")
      .to_return(status: 502, body: "<html>bad telegram-secret-1</html>")

    report = assert_error_reported(JSON::ParserError) do
      assert_raises(DurableAssistants::Telegram::Unknown) do
        DurableAssistants::Telegram.me(TOKEN)
      end
    end

    assert report.handled
    assert_not_includes report.inspect, "telegram-secret-1"
    assert_not_includes report.inspect, TOKEN
  end

  test "unexpected JSON.parse failure propagates out of Telegram.call" do
    stub_request(:post, "https://#{DurableAssistants::Telegram::HOST}/bot#{TOKEN}/getMe")
      .to_return(status: 200, body: "trigger-bug")
    singleton = JSON.singleton_class
    singleton.alias_method :original_parse_for_telegram_test, :parse
    singleton.define_method(:parse) do |source, **opts|
      raise NoMethodError, "unexpected parse failure" if source == "trigger-bug"
      original_parse_for_telegram_test(source, **opts)
    end

    assert_raises(NoMethodError) { DurableAssistants::Telegram.me(TOKEN) }
  ensure
    if singleton.method_defined?(:original_parse_for_telegram_test)
      singleton.alias_method :parse, :original_parse_for_telegram_test
      singleton.remove_method :original_parse_for_telegram_test
    end
  end
end
