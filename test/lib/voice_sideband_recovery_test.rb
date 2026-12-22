require "test_helper"
require "async/barrier"
require "async/queue"
require "async/http/server"
require "async/websocket/adapters/http"
require_relative "../test_helpers/agent_test_helper"

class VoiceSidebandRecoveryTest < ActiveSupport::TestCase
  include AgentTestHelper

  # Outside DurableAssistants::Live::LOST so the test helper's hang guard never
  # gets caught by Live.attach_once and disguised as Live::Error (TimeoutError).
  SidebandTimeout = Class.new(StandardError)
  SIDEBAND_TIMEOUT = 15

  test "a transient handshake failure attaches again without losing the session" do
    script = [ 503, [ said("Hello", "first"), closed ] ]
    output = StringIO.new
    events = requests = nil
    report = Sync do
      assert_error_reported(DurableAssistants::Live::Error) do
        events, requests = with_logger(output) { listen(*script) }
      end
    end

    assert report.handled
    assert_includes report.error.message, "HTTP 503"
    assert_equal 4, report.context[:call_id]
    assert_no_match(/private response body|private response header|synthetic-key|live_fixture|Hello/, report.inspect)
    assert_match(/Voice call 4 sideband attempt=1 at=\S+ stage=connect failed error=ConnectionError http=503/, output.string)
    assert_match(/Voice call 4 sideband attempt=2 at=\S+ opened http=upgraded/, output.string)
    assert_no_match(/private response body|private response header|synthetic-key|live_fixture|Hello/, output.string)

    assert_equal [ said("Hello", "first"), closed ], events
    assert_equal [ "live_fixture", "live_fixture" ], requests
  end

  test "a dropped stream keeps the first words and ignores replayed deltas on reattach" do
    first = said("Hello ", "first")
    events = requests = outcome = nil
    report = Sync do
      assert_error_reported(DurableAssistants::Live::Error) do
        events, requests, outcome = listen([ first ], [ first, said("again", "second"), closed ])
      end
    end
    transcript = Agent::VoiceCall::Transcript.new
    events.each { transcript << it }

    assert report.handled
    assert_includes report.error.message, "closed before session.closed"
    assert_equal 4, report.context[:call_id]
    assert_equal "Caller: Hello again", transcript.lines("Assistant")
    assert_equal "remote_hangup", transcript.closed
    assert_equal 2, requests.size
    assert_equal :reattached, outcome
  end

  test "an abnormal close reports the read stage and its code and keeps the words across one reattach" do
    first = said("Hello ", "first")
    drop = ->(socket) do
      socket.write(first.to_json)
      socket.flush
      socket.close(1011, "private close reason")
    end
    output = StringIO.new
    events = requests = outcome = nil
    report = Sync do
      assert_error_reported(DurableAssistants::Live::Error) do
        events, requests, outcome = with_logger(output) { listen(drop, [ first, said("again", "second"), closed ]) }
      end
    end
    transcript = Agent::VoiceCall::Transcript.new
    events.each { transcript << it }

    assert report.handled
    assert_includes report.error.message, "WebSocket 1011"
    assert_no_match(/private close reason|Hello|synthetic-key|live_fixture/, report.inspect)
    assert_match(/stage=read failed error=ClosedError http=unknown ws_close=1011/, output.string)
    assert_no_match(/private close reason|Hello|synthetic-key|live_fixture/, output.string)
    assert_equal "Caller: Hello again", transcript.lines("Assistant")
    assert_equal :reattached, outcome
    assert_equal 2, requests.size
  end

  test "a forbidden handshake is not retried and reports only the HTTP status" do
    requests = []
    failure = assert_raises(DurableAssistants::Live::Error) { listen(403, requests:) }

    assert_equal [ "live_fixture" ], requests
    assert_equal "Lost the call's events (ConnectionError, HTTP 403)", failure.message
  end

  test "a 400 on the first attach fails at once with no second attempt and no reattach" do
    requests, output = [], StringIO.new
    failure = with_logger(output) do
      assert_raises(DurableAssistants::Live::Error) { listen(refused("unknown_parameter"), [ said("Hello", "first"), closed ], requests:) }
    end

    assert_not defined?(DurableAssistants::Live::FIRST_ATTACH_WAIT)
    assert_equal [ "live_fixture" ], requests
    assert_equal "Lost the call's events (ConnectionError, HTTP 400)", failure.message
    assert_nil failure.cause
    assert_match(/attempt=1 at=\S+ stage=connect failed error=ConnectionError http=400 .*provider_code=unknown_parameter provider_type=invalid_request_error$/, output.string)
    assert_no_match(/attempt=2/, output.string)
    assert_no_match(/private detail|synthetic-key|live_fixture|Hello/, output.string)
  end

  test "a 400 with unknown code and private body stops on attempt 1 without leaking details" do
    requests, output = [], StringIO.new
    failure = with_logger(output) do
      assert_raises(DurableAssistants::Live::Error) { listen(refused("private_detail", type: "private_type"), requests:) }
    end

    assert_equal [ "live_fixture" ], requests
    assert_equal "Lost the call's events (ConnectionError, HTTP 400)", failure.message
    assert_nil failure.cause
    assert_match(/attempt=1 at=\S+ stage=connect failed error=ConnectionError http=400 .*provider_code=unknown provider_type=unknown$/, output.string)
    assert_no_match(/private.detail|private_type|synthetic-key|live_fixture/, output.string)
  end

  test "non-JSON, invalid, ambiguous, nested and oversized refusal bodies report unknown labels" do
    known = { code: "unknown_parameter", type: "invalid_request_error" }
    malformed = [
      refused_body('{"error":'),
      refused_body('{"error":["unknown_parameter","invalid_request_error"]}'),
      refused_body('{"error":{"code":"unknown_parameter","code":"unknown_parameter","type":"invalid_request_error"}}'),
      refused_body({ error: known, payload: 10.times.reduce(nil) { |inside| [ inside ] } }.to_json),
      refused_body({ error: known.merge(message: "é" * 2_050) }.to_json),
      refused_body({ error: known }.to_json, content_type: "text/plain")
    ]
    malformed.each do |refusal|
      output, requests = StringIO.new, []
      with_logger(output) do
        assert_raises(DurableAssistants::Live::Error) { listen(refusal, requests:) }
      end
      assert_equal 1, requests.length
      assert_match(/attempt=1 .*http=400 .*provider_code=unknown provider_type=unknown$/, output.string)
    end
  end

  test "a 400 on first attach leaves a safe transcript notice and never accepts again" do
    install_sidecar_settings
    agent = create_user.agents.sole
    create_conversation(agent)
    call = agent.voice_calls.create!(delivery_id: "fixture-delivery", event_id: "fixture-event", session_id: "live_fixture",
      body_digest: "fixture")
    accept = stub_request(:post, "https://api.openai.com/v1/live/sessions/live_fixture/accept")
    config = ActiveSupport::OrderedOptions.new.merge!(api_key: "synthetic-key", model: "gpt-live-fixture")
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil }.to_json)
    posts = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/phone-reports").to_return do |request|
      posts << JSON.parse(request.body)
      { status: 200, body: { id: 5 }.to_json }
    end
    requests = []
    with_sideband(refused("unknown_parameter"), requests:) do
      call.answer(config)
      call.answer(config)
    end
    VoiceCallReportJob.perform_now(call.reload.post_call_report)
    assert_requested accept, times: 1
    assert_equal [ "live_fixture" ], requests
    assert_equal "accepted", call.reload.outcome
    assert call.post_call_report.incomplete?
    assert_nil call.post_call_report.transcript
    assert_equal "Call summary unavailable.", words(posts.sole.fetch("content")).split("]\n\n", 2).last
  ensure
    remove_sidecar_settings
  end

  test "a timeout before any handshake response does not take the 400 retry" do
    original = Async::WebSocket::Client.method(:connect)
    attempts = 0
    Async::WebSocket::Client.define_singleton_method(:connect) do |*, **|
      attempts += 1
      raise Async::TimeoutError, "private unconfirmed outcome"
    end
    failure = assert_raises(DurableAssistants::Live::Error) do
      DurableAssistants::Live.attach("synthetic-key", "live_fixture") { flunk "nothing connected" }
    end
    assert_equal 1, attempts
    assert_equal "Lost the call's events (TimeoutError)", failure.message
    assert_nil failure.cause
  ensure
    Async::WebSocket::Client.define_singleton_method(:connect, original)
  end

  test "a TLS listener that prefers HTTP/2 sees an HTTP/1.1 upgrade at the same Live session path" do
    events, requests = listen([ said("Hello", "first"), closed ], tls: true)

    assert_equal [ said("Hello", "first"), closed ], events
    assert_equal [ "v1/live/sessions/live_fixture/attach" ], requests
  end

  test "two transient refusals stop after the second attempt" do
    requests = []
    failure = assert_raises(DurableAssistants::Live::Error) { listen(503, 503, requests:) }
    assert_equal 2, requests.size
    assert_match(/HTTP 503/, failure.message)
  end

  test "the real parsed sideband records only allowlisted tool labels before yielding" do
    output = StringIO.new
    frames = [ tool_event("ask_agent"), tool_event("private unexpected name"), said("private words", "private-frame"), closed ]
    seen = []
    with_logger(output) do
      with_sideband(frames, requests: []) do
        DurableAssistants::Live.attach("synthetic-key", "live_fixture", call_id: 4) do |frame, _|
          next unless DurableAssistants::Live.function_call(frame)

          seen << output.string.lines(chomp: true).grep(/^Voice sideband tool=/).last
        end
      end
    end
    assert_equal [ "Voice sideband tool=ask_agent", "Voice sideband tool=unknown" ], seen
    assert_no_match(/private|synthetic-key|live_fixture/, output.string)
  end

  test "the sideband fixture's hang guard raises its own error with server state, not Live::Error(TimeoutError)" do
    hang = ->(_socket) { Async::Queue.new.dequeue }
    error = assert_raises(VoiceSidebandRecoveryTest::SidebandTimeout) do
      with_sideband(hang, requests: [], timeout: 0.05) do
        DurableAssistants::Live.attach("synthetic-key", "live_fixture", call_id: 4) { }
      end
    end
    assert_match(/accepted=1 requests=1 remaining=0/, error.message)
  end

  private
    def with_logger(output)
      original = Rails.logger
      Rails.logger = ActiveSupport::Logger.new(output)
      yield
    ensure
      Rails.logger = original
    end

    def said(words, id) = { "type" => "session.input_transcript.delta", "delta" => words, "event_id" => id }
    def closed = { "type" => "session.closed", "reason" => "remote_hangup" }

    def tool_event(name)
      { "type" => "response.event", "event" => { "type" => "response.output_item.done",
        "item" => { "type" => "function_call", "name" => name, "call_id" => "private call id", "arguments" => '{"question":"private args"}' } } }
    end

    def refused(code, type: "invalid_request_error")
      refused_body({ error: { code:, type:, message: "private detail: synthetic-key live_fixture", param: "private arg" } }.to_json)
    end

    def refused_body(body, content_type: "application/json; charset=utf-8")
      Protocol::HTTP::Response[400, { "content-type" => content_type, "x-fixture" => "private response header" }, [ body ]]
    end

    def listen(*script, requests: [], tls: false)
      with_sideband(*script, requests:, tls:) do
        events = []
        outcome = DurableAssistants::Live.attach("synthetic-key", "live_fixture", call_id: 4) { events << it }
        [ events, requests, outcome ]
      end
    end

    # Redirect only the destination. The HTTP refusal and WebSocket frames go
    # through the real client so this checks the pinned gem's failure mode.
    def with_sideband(*script, requests:, tls: false, timeout: SIDEBAND_TIMEOUT)
      connect = Async::WebSocket::Client.method(:connect)
      TCPServer.open("127.0.0.1", 0) do |listener|
        listener.listen(Socket::SOMAXCONN)
        host = "#{tls ? 'localhost' : '127.0.0.1'}:#{listener.local_address.ip_port}"
        endpoint = Async::HTTP::Endpoint.parse("#{tls ? 'wss' : 'ws'}://#{host}/live_fixture",
          **(tls ? {} : { protocol: Async::HTTP::Protocol::HTTP11 }))
        listener = OpenSSL::SSL::SSLServer.new(listener, tls_context) if tls
        accepted = 0
        server = Async::HTTP::Server.for(endpoint) do |request|
          requests << request.path.delete_prefix("/")
          response = script.shift or raise "Unexpected sideband request"
          if tls && (request.method != "GET" || request.path != "/v1/live/sessions/live_fixture/attach")
            next Protocol::HTTP::Response[400, { "connection" => "close" }, [ "private TLS response body" ]]
          end

          case response
          when Integer
            Protocol::HTTP::Response[response, { "connection" => "close", "x-fixture" => "private response header" }, [ "private response body" ]]
          when Protocol::HTTP::Response then response
          else
            Async::WebSocket::Adapters::HTTP.open(request) do |socket|
              if response.respond_to?(:call)
                response.call(socket)
              else
                response.each { |event| socket.write(event.to_json) }
                socket.flush
              end
            end
          end
        end
        Async::WebSocket::Client.define_singleton_method(:connect) do |remote, **options, &block|
          local = tls ? Async::HTTP::Endpoint.parse("wss://#{host}#{remote.path}", alpn_protocols: remote.alpn_protocols) : endpoint
          connect.call(local, **options, &block)
        end
        Sync do |task|
          barrier = Async::Barrier.new
          ready = Async::Queue.new
          worker = task.async do
            ready.enqueue(true)
            loop do
              peer = listener.accept
              accepted += 1
              barrier.async do
                address = peer.respond_to?(:remote_address) ? peer.remote_address : nil
                server.accept(peer, address)
              ensure
                peer.close unless peer.closed?
              end
            end
          end
          ready.dequeue
          begin
            task.with_timeout(timeout, SidebandTimeout, "Sideband fixture timed out") { yield }
          rescue SidebandTimeout
            raise SidebandTimeout, "Sideband fixture timed out after #{timeout}s (accepted=#{accepted} requests=#{requests.size} remaining=#{script.size})"
          end
        ensure
          worker&.stop
          barrier&.stop
        end
      end
    ensure
      Async::WebSocket::Client.define_singleton_method(:connect, connect)
    end

    def tls_context
      key = OpenSSL::PKey::EC.generate("prime256v1")
      cert = OpenSSL::X509::Certificate.new
      cert.version, cert.serial, cert.public_key = 2, 1, key
      cert.subject = cert.issuer = OpenSSL::X509::Name.parse("/CN=localhost")
      cert.not_before, cert.not_after = 1.minute.ago, 1.minute.from_now
      cert.sign(key, OpenSSL::Digest.new("SHA256"))
      OpenSSL::SSL::SSLContext.new.tap do |context|
        context.cert, context.key = cert, key
        context.alpn_select_cb = ->(protocols) { protocols.include?("h2") ? "h2" : "http/1.1" }
      end
    end
end
