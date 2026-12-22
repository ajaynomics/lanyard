require "test_helper"

class GoogleJsonParseTest < ActiveSupport::TestCase
  test "refresh, request, and download report JSON::ParserError without quoting raw response bodies" do
    stub_request(:post, DurableAssistants::Google::TOKEN_URL.to_s)
      .to_return(status: 502, body: "<html>bad token-secret-1</html>")
    refresh_report = assert_error_reported(JSON::ParserError) do
      assert_raises(DurableAssistants::Google::RefreshError) do
        DurableAssistants::Google.refresh({ "client_id" => "cid", "client_secret" => "csec" }, "rt")
      end
    end
    assert refresh_report.handled
    assert_not_includes refresh_report.inspect, "token-secret-1"

    url = "#{DurableAssistants::Google::CALENDAR}/users/me/calendarList/primary"
    stub_request(:get, url).to_return(status: 200, body: "not json req-secret-2")
    request_report = assert_error_reported(JSON::ParserError) do
      assert_equal({}, DurableAssistants::Google.request("tok", :get, url))
    end
    assert request_report.handled
    assert_not_includes request_report.inspect, "req-secret-2"

    stub_request(:get, url).to_return(status: 204, body: "")
    assert_no_error_reported do
      assert_equal({}, DurableAssistants::Google.request("tok", :get, url))
    end

    dl_url = "#{DurableAssistants::Google::DRIVE}/files/f1"
    stub_request(:get, dl_url).to_return(status: 502, body: "not json dl-secret-3")
    download_report = assert_error_reported(JSON::ParserError) do
      assert_raises(DurableAssistants::Google::Error) do
        DurableAssistants::Google.download("tok", dl_url)
      end
    end
    assert download_report.handled
    assert_not_includes download_report.inspect, "dl-secret-3"
  end

  test "unexpected JSON.parse failure propagates out of Google.request" do
    url = "#{DurableAssistants::Google::CALENDAR}/users/me/calendarList/primary"
    stub_request(:get, url).to_return(status: 200, body: "trigger-bug")
    singleton = JSON.singleton_class
    singleton.alias_method :original_parse_for_google_test, :parse
    singleton.define_method(:parse) do |source, **opts|
      raise NoMethodError, "unexpected parse failure" if source == "trigger-bug"
      original_parse_for_google_test(source, **opts)
    end

    assert_raises(NoMethodError) { DurableAssistants::Google.request("tok", :get, url) }
  ensure
    if singleton.method_defined?(:original_parse_for_google_test)
      singleton.alias_method :parse, :original_parse_for_google_test
      singleton.remove_method :original_parse_for_google_test
    end
  end
end
