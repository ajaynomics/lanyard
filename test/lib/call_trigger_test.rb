require "test_helper"
require "tmpdir"

class CallTriggerTest < ActiveSupport::TestCase
  test "missing token file returns nil quietly" do
    Dir.mktmpdir do |dir|
      assert_no_error_reported do
        assert_nil DurableAssistants::CallTrigger.token(File.join(dir, "missing-token"))
      end
    end
  end

  test "unreadable token path reports the error class without quoting the path and returns nil" do
    Dir.mktmpdir("call-trigger-secret-dir") do |dir|
      report = assert_error_reported(RuntimeError) do
        assert_nil DurableAssistants::CallTrigger.token(dir)
      end

      assert report.handled
      assert_includes report.error.message, "Errno::EISDIR"
      assert_not_includes report.inspect, "call-trigger-secret-dir"
    end
  end

  # Net::HTTP.start follows http_proxy from the environment unless given a nil proxy: a proxy left in the
  # install's environment must not see the gateway's bearer or ring a number itself.
  test "an http_proxy in the environment is not followed: the POST goes to the gateway's own address or nowhere" do
    proxy = TCPServer.new("127.0.0.1", 0)
    proxied = Queue.new
    listener = Thread.new do
      client = proxy.accept
      proxied << client.gets
      client.write("HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
      client.close
    end
    environment = ENV.to_h.slice("http_proxy", "HTTP_PROXY", "no_proxy", "NO_PROXY")
    ENV.update("http_proxy" => "http://127.0.0.1:#{proxy.addr[1]}", "HTTP_PROXY" => nil, "no_proxy" => nil, "NO_PROXY" => nil)
    WebMock.disable!

    # gateway.example.test never resolves, so going direct cannot be sent.
    assert_raises(DurableAssistants::CallTrigger::NotSent) do
      DurableAssistants::CallTrigger.ring("http://gateway.example.test:8080/ring", "synthetic-token", "16135550142")
    end
    assert proxied.empty?, "nothing reached the proxy: #{proxied.pop(timeout: 0).inspect}"
  ensure
    WebMock.enable!
    ENV.update(%w[ http_proxy HTTP_PROXY no_proxy NO_PROXY ].index_with { environment&.[](it) }) if environment
    listener&.kill
    proxy&.close
  end
end
