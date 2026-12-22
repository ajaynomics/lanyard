require "test_helper"

class ClioTest < ActiveSupport::TestCase
  test "refresh and request report JSON::ParserError without quoting raw response bodies" do
    stub_request(:post, "#{DurableAssistants::Clio::HOST}/oauth/token")
      .to_return(status: 502, body: "<html>bad clio-token-secret</html>")
    refresh_report = assert_error_reported(JSON::ParserError) do
      assert_raises(DurableAssistants::Clio::Error) do
        DurableAssistants::Clio.refresh({ client_id: "cid", client_secret: "csec" }, "rt")
      end
    end
    assert refresh_report.handled
    assert_not_includes refresh_report.inspect, "clio-token-secret"

    url = "#{DurableAssistants::Clio::API}/matters.json"
    stub_request(:get, url).to_return(status: 200, body: "not json clio-api-secret")
    request_report = assert_error_reported(JSON::ParserError) do
      assert_equal({}, DurableAssistants::Clio.request("tok", :get, "matters"))
    end
    assert request_report.handled
    assert_not_includes request_report.inspect, "clio-api-secret"

    stub_request(:get, url).to_return(status: 204, body: "")
    assert_no_error_reported do
      assert_equal({}, DurableAssistants::Clio.request("tok", :get, "matters"))
    end
  end

  test "unexpected JSON.parse failure propagates out of Clio.request" do
    stub_request(:get, "#{DurableAssistants::Clio::API}/matters.json").to_return(status: 200, body: "trigger-bug")
    singleton = JSON.singleton_class
    singleton.alias_method :original_parse_for_clio_test, :parse
    singleton.define_method(:parse) do |source, **opts|
      raise NoMethodError, "unexpected parse failure" if source == "trigger-bug"
      original_parse_for_clio_test(source, **opts)
    end

    assert_raises(NoMethodError) { DurableAssistants::Clio.request("tok", :get, "matters") }
  ensure
    if singleton.method_defined?(:original_parse_for_clio_test)
      singleton.alias_method :parse, :original_parse_for_clio_test
      singleton.remove_method :original_parse_for_clio_test
    end
  end

  test "malformed paging URL reports URI::InvalidURIError without quoting the URL" do
    report = assert_error_reported(URI::InvalidURIError) do
      assert_nil DurableAssistants::Clio.next_page_token("meta" => { "paging" => { "next" => "https://app.clio.com/bad url/secret-next" } })
    end

    assert report.handled
    assert_not_includes report.inspect, "secret-next"
  end
end
