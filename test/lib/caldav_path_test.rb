require "test_helper"
require_relative "../test_helpers/caldav_test_helper"

class CaldavPathTest < ActiveSupport::TestCase
  include CaldavTestHelper

  setup { install_caldav }
  teardown { remove_caldav }

  test "invalid DAV href reports URI::InvalidURIError without leaking the href and skips only that entry" do
    xml = <<~XML
      <?xml version="1.0" encoding="utf-8"?>
      <D:multistatus xmlns:D="DAV:" xmlns:C="urn:ietf:params:xml:ns:caldav">
        <D:response>
          <D:href>/agent-1/</D:href>
          <D:propstat><D:prop><D:owner><D:href>/agent-1/</D:href></D:owner></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
        </D:response>
        <D:response>
          <D:href>/agent-1/calendar/</D:href>
          <D:propstat><D:prop><D:displayname>Work</D:displayname><D:resourcetype><D:collection/><C:calendar/></D:resourcetype><C:supported-calendar-component-set><C:comp name="VEVENT"/></C:supported-calendar-component-set><D:owner><D:href>/agent-1/</D:href></D:owner></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
        </D:response>
        <D:response>
          <D:href>https://caldav.example.com/bad href/alice-secret@example.com</D:href>
          <D:propstat><D:prop><D:displayname>Broken</D:displayname><D:resourcetype><D:collection/><C:calendar/></D:resourcetype><C:supported-calendar-component-set><C:comp name="VEVENT"/></C:supported-calendar-component-set></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
        </D:response>
      </D:multistatus>
    XML
    stub_request(:propfind, "#{CaldavTestHelper::URL}/agent-1/").to_return(status: 207, body: xml)

    lists = nil
    report = assert_error_reported(URI::InvalidURIError) do
      lists = DurableAssistants::Caldav.new("agent-1", "app-password").lists
    end

    assert report.handled
    assert_not_includes report.inspect, "alice-secret@example.com"
    assert_equal [ "calendar" ], lists.pluck(:list)
  end

  # Net::HTTP.start follows http_proxy from the environment unless given a nil proxy: a proxy left in the
  # install's environment must not see a calendar's password or its events.
  test "an http_proxy in the environment is not followed: the request goes to the calendar server or nowhere" do
    proxy = TCPServer.new("127.0.0.1", 0)
    proxied = Queue.new
    listener = Thread.new do
      client = proxy.accept
      proxied << client.gets
      client.write("HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
      client.close
    end
    environment = ENV.to_h.slice("http_proxy", "HTTP_PROXY", "no_proxy", "NO_PROXY")
    ENV.update("http_proxy" => "http://127.0.0.1:#{proxy.addr[1]}", "HTTP_PROXY" => nil, "no_proxy" => nil, "NO_PROXY" => nil)
    WebMock.disable!

    # caldav.example.test never resolves, so going direct cannot connect.
    error = assert_raises(DurableAssistants::Caldav::Error) do
      DurableAssistants::Caldav.new("agent-1", "app-password", home: "http://caldav.example.test:8080/agent-1/").lists
    end
    assert_match(/\ACould not reach the calendar server \((SocketError|ResolutionError)\)\.\z/, error.message)
    assert proxied.empty?, "nothing reached the proxy: #{proxied.pop(timeout: 0).inspect}"
  ensure
    WebMock.enable!
    ENV.update(%w[ http_proxy HTTP_PROXY no_proxy NO_PROXY ].index_with { environment&.[](it) }) if environment
    listener&.kill
    proxy&.close
  end
end
