require "test_helper"

class LinkTest < ActiveSupport::TestCase
  test "non-JSON response reports JSON::ParserError without quoting raw body and raises Link::Error" do
    stub_request(:get, "#{DurableAssistants::Link::API}/spend_requests/req_1")
      .to_return(status: 502, body: "<html>bad card-4242</html>")

    report = assert_error_reported(JSON::ParserError) do
      assert_raises(DurableAssistants::Link::Error) do
        DurableAssistants::Link.retrieve("tok", "req_1")
      end
    end

    assert report.handled
    assert_not_includes report.inspect, "card-4242"
  end

  test "unexpected JSON.parse failure propagates out of Link.perform" do
    stub_request(:get, "#{DurableAssistants::Link::API}/spend_requests/req_1")
      .to_return(status: 200, body: "trigger-bug")
    singleton = JSON.singleton_class
    singleton.alias_method :original_parse_for_link_test, :parse
    singleton.define_method(:parse) do |source, **opts|
      raise NoMethodError, "unexpected parse failure" if source == "trigger-bug"
      original_parse_for_link_test(source, **opts)
    end

    assert_raises(NoMethodError) { DurableAssistants::Link.retrieve("tok", "req_1") }
  ensure
    if singleton.method_defined?(:original_parse_for_link_test)
      singleton.alias_method :parse, :original_parse_for_link_test
      singleton.remove_method :original_parse_for_link_test
    end
  end
end
