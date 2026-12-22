require "test_helper"
require "async"
require "async/queue"
require "protocol/rack"
require "protocol/http/body/readable"
require_relative "../../test_helpers/agent_test_helper"

class Sidecar::ForgeFilesTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  BOUND = 10

  setup do
    install_sidecar_settings
    @user = create_user
    @conversation = create_conversation(@user.agents.sole)
    @call = @conversation.invocations.create!(task_id: "7", call_id: "forge_call", tool_name: "forge", arguments: {},
      digest: "a" * 64, state: :running, started_at: Time.current)
  end
  teardown { remove_sidecar_settings }

  test "a forge upload preflight names a live call but cannot invent its transfer" do
    with_binding do
      post "/agent/uploads", headers: forge_headers("push-check", "f" * 32)
      assert_response :not_found
    end
  end

  test "the typed caller stages a verified file and the generic callback cannot fetch it" do
    with_binding do
      client = Object.new
      client.define_singleton_method(:forge_file) do |_access, _conversation, **offer|
        yield_transfer.call(offer)
      end
      bytes = "synthetic binary\x00\xff".b
      sha = Digest::SHA256.hexdigest(bytes)
      delivered = nil
      transfer = lambda do |offer|
        delivered = offer.fetch(:transfer)
        post "/agent/files", headers: forge_headers("stage", delivered)
        assert_response :ok
        assert_equal bytes.bytesize.to_s, response.headers["Content-Length"]
        assert_equal bytes, response.body.b
        post "/agent/files", headers: rails_bearer, as: :json, params: { actorId: @user.id.to_s,
          workspaceId: @conversation.agent_id.to_s, conversationId: @conversation.durable_id, taskId: @call.task_id, callId: @call.call_id }
        assert_response :gone
        { "transferred" => true }
      end
      client.define_singleton_method(:yield_transfer) { transfer }
      seam = ForgeFiles.new(@call, client: client)
      result = seam.stage(io: StringIO.new(bytes), bytes: bytes.bytesize, sha256: sha)
      assert_equal "/home/agent/.forge/#{sha}.bundle", result.path
      post "/agent/files", headers: forge_headers("stage", delivered)
      assert_response :not_found
      assert_empty @call.reload.held_files
      assert_raises(ForgeFiles::Invalid) { seam.stage(io: StringIO.new("wrong"), bytes: bytes.bytesize, sha256: sha) }
      assert_raises(ForgeFiles::TooLarge) { seam.stage(io: StringIO.new, bytes: ForgeFiles::MAX_BYTES + 1, sha256: sha) }
    end
  end

  test "only a verified binary upload is consumed, once, with nothing in the ledger or log" do
    bytes = "synthetic\x00forge-private-marker\xff".b
    sha = Digest::SHA256.hexdigest(bytes)
    logs = StringIO.new
    capture = ActiveSupport::Logger.new(logs, level: :debug)
    Rails.logger.broadcast_to(capture)
    client = Object.new
    receive = lambda do |offer|
      headers = forge_headers("push", offer.fetch(:transfer))
      assert_equal 204, raw_upload(headers, Input.new(bytes), bytes.bytesize)
      replay = Input.new(bytes)
      assert_equal 409, raw_upload(headers, replay, bytes.bytesize)
      assert_equal 0, replay.reads
      { "transferred" => true }
    end
    client.define_singleton_method(:forge_file) { |*, **offer| receive.call(offer) }
    with_binding do
      read = ForgeFiles.new(@call, client: client).take(bytes: bytes.bytesize, sha256: sha) do |io|
        assert_equal bytes.bytesize, io.stat.size
        io.read
      end
      assert_equal bytes, read
      assert_empty @conversation.uploads
      assert_empty @call.reload.held_files
      assert_nil @call.result
      assert_no_match(/forge-private-marker|#{Regexp.escape(RAILS_TOKEN)}|incoming-/, logs.string)
      assert_no_match(/forge-private-marker|#{Regexp.escape(RAILS_TOKEN)}/, @call.attributes.to_json)
    end
  ensure
    Rails.logger.stop_broadcasting_to(capture)
  end

  test "wrong hash, short, long, interrupted and extra-byte uploads cannot expose a staged file" do
    bytes = "binary\x00".b
    with_binding do
      ForgeFiles::Session.start(@call, :push, bytes.bytesize, Digest::SHA256.hexdigest(bytes)) do |session|
        headers = forge_headers("push", session.id)
        [ bytes.chop, bytes + "x", "x" * bytes.bytesize ].each do |bad|
          assert_no_error_reported { assert_equal 422, raw_upload(headers, Input.new(bad), bytes.bytesize) }
          assert_raises(Errno::ENOENT) { session.open }
        end
        interrupted = Input.new(bytes)
        def interrupted.read(*) = raise(EOFError)
        report = assert_error_reported(RuntimeError) { assert_equal 422, raw_upload(headers, interrupted, bytes.bytesize) }
        assert report.handled
        assert_includes report.error.message, "EOFError"
        assert_raises(Errno::ENOENT) { session.open }
        too_large = Input.new(bytes)
        assert_equal 413, raw_upload(headers, too_large, ForgeFiles::MAX_BYTES + 1)
        assert_equal 0, too_large.reads
        assert_equal 204, raw_upload(headers, Input.new(bytes), bytes.bytesize)
      end
    end
  end

  test "wrong transport, binding, caller and stale invocations are refused before request body reads" do
    bytes = "fixture"
    with_binding do
      ForgeFiles::Session.start(@call, :push, bytes.bytesize, Digest::SHA256.hexdigest(bytes)) do |session|
        headers = forge_headers("push", session.id)
        other = create_user(name: "Robin").agents.sole
        bound = { agent_id: @conversation.agent_id, workspace_id: @call.workspace.id }
        [
          [ 401, headers.merge(rails_bearer(SIDECAR_TOKEN)) ],
          [ 404, headers.merge("X-Forwarded-For" => "203.0.113.9") ],
          [ 403, headers.merge("X-Forge-Actor" => other.user_id.to_s) ],
          [ 404, headers.merge("X-Forge-Actor" => other.user_id.to_s, "X-Forge-Agent" => other.id.to_s) ],
          [ 404, headers.merge("X-Forge-Conversation" => "99") ],
          [ 422, headers.merge("X-Forge-Transfer" => "../other") ]
        ].each { |code, given| assert_unread(code, given, bytes) }
        [ "application/json", "application/x-www-form-urlencoded" ].each do |type|
          body = Input.new(bytes)
          assert_equal 422, raw_upload(headers, body, bytes.bytesize, type: type, path: "/agent/uploads.json/")
          assert_equal 0, body.reads
        end
        with_setting(:pi_durable, :forge_files, bound.merge(workspace_id: other.workspace_id)) { assert_unread(403, headers, bytes) }
        @conversation.agent.update!(paused_at: Time.current)
        assert_unread 403, headers, bytes
        @conversation.agent.update!(paused_at: nil)
        [ { tool_name: "send_email" }, { call_id: "helper/inner" }, { started_at: nil },
          { started_at: 6.minutes.ago }, { state: :succeeded } ].each do |change|
          @call.update!(**{ tool_name: "forge", call_id: "forge_call", started_at: Time.current, state: :running }.merge(change))
          assert_unread 403, forge_headers("push", session.id), bytes
          post "/agent/files", headers: forge_headers("stage", session.id)
          assert_response :forbidden
        end
        assert_raises(Errno::ENOENT) { session.open }
        assert_empty @conversation.uploads
      end
    end
  end

  test "forge stage download and stream IO errors report before failing the transfer" do
    io = Object.new
    io.define_singleton_method(:read) { |*| raise Errno::EIO, "disk read failed" }
    io.define_singleton_method(:close) { nil }
    stream = Sidecar::ForgeFileCallbacks::Stream.new(io)

    stream_report = assert_error_reported(RuntimeError) do
      raised = assert_raises(IOError) { stream.each { |_| } }
      assert_equal "forge_file_transfer_failed", raised.message
      assert_nil raised.cause
    end
    assert_not stream_report.handled
    assert_includes stream_report.error.message, "Errno::EIO"

    bytes = "stage bytes"
    with_binding do
      ForgeFiles::Session.start(@call, :stage, bytes.bytesize, Digest::SHA256.hexdigest(bytes)) do |session|
        singleton = ForgeFiles::Session.singleton_class
        singleton.alias_method :original_find_for_test, :find
        original = singleton.instance_method(:original_find_for_test)
        singleton.define_method(:find) do |invocation, id, mode|
          found = original.bind_call(self, invocation, id, mode)
          found.define_singleton_method(:open) { raise IOError, "stage open failed" }
          found
        end

        download_report = assert_error_reported(RuntimeError) do
          post "/agent/files", headers: forge_headers("stage", session.id)
          assert_response :unprocessable_content
        end
        assert download_report.handled
        assert_includes download_report.error.message, "IOError"
      ensure
        if singleton.method_defined?(:original_find_for_test)
          singleton.alias_method :find, :original_find_for_test
          singleton.remove_method :original_find_for_test
        end
      end
    end
  end

  test "a stalled forge upload times out under the async scheduler, reports, and exposes no file" do
    bytes = "binary\x00".b
    with_binding do
      ForgeFiles::Session.start(@call, :push, bytes.bytesize, Digest::SHA256.hexdigest(bytes)) do |session|
        entered = false
        stalled_body = Class.new(Protocol::HTTP::Body::Readable) do
          def initialize(on_enter) = (@on_enter, @queue = on_enter, Async::Queue.new)

          def read
            @on_enter.call
            Async::Task.current.with_timeout(BOUND) { @queue.pop }
          rescue Async::TimeoutError
            raise Minitest::Assertion, "#{BOUND}s timeout waiting for stalled forge upload timeout"
          end
        end.new(-> { entered = true })
        input = Protocol::Rack::Input.new(stalled_body)
        seen_durations = []
        report = nil
        status = nil

        Sync do
          scheduler = Fiber.scheduler
          scheduler.define_singleton_method(:timeout_after) do |duration, exception, message, &block|
            seen_durations << duration
            super(0, exception, message, &block)
          end
          report = assert_error_reported(RuntimeError) do
            status = raw_upload(forge_headers("push", session.id), input, bytes.bytesize)
          end
        end

        assert entered, "expected stalled upload body read to be entered"
        assert_equal 422, status
        assert_equal 1, seen_durations.size, "only the stalled read is timed"
        assert_operator seen_durations.sole, :>, 0
        assert_operator seen_durations.sole, :<=, Sidecar::ForgeFileCallbacks::UPLOAD_WITHIN
        assert report.handled
        assert_includes report.error.message, "Timeout::Error"
        assert_raises(Errno::ENOENT) { session.open }
      end
    end
  end

  test "the upload's deadline bounds only its reads: a slow binding check after a whole body is not cut off, and the file is stored" do
    bytes = "binary\x00".b
    with_fake_monotonic_clock do |advance, now|
      with_binding do
        ForgeFiles::Session.start(@call, :push, bytes.bytesize, Digest::SHA256.hexdigest(bytes)) do |session|
          seen_durations = []
          status = nil
          Sync do
            scheduler = Fiber.scheduler
            scheduler.define_singleton_method(:timeout_after) do |duration, exception, message, &block|
              seen_durations << duration
              expires_at = now.call + duration
              result = super(duration, exception, message, &block)
              raise exception, message if now.call >= expires_at
              result
            end
            singleton = ForgeFiles::Binding.singleton_class
            singleton.alias_method :original_check_for_test, :check!
            singleton.define_method(:check!) do |invocation|
              advance.call(Sidecar::ForgeFileCallbacks::UPLOAD_WITHIN + 10)
              original_check_for_test(invocation)
            end
            assert_no_error_reported { status = raw_upload(forge_headers("push", session.id), Input.new(bytes), bytes.bytesize) }
          ensure
            singleton.alias_method :check!, :original_check_for_test
            singleton.remove_method :original_check_for_test
          end

          assert_equal 204, status
          assert_equal [ Sidecar::ForgeFileCallbacks::UPLOAD_WITHIN.to_f ] * 2, seen_durations
          assert_equal bytes, session.open(&:read)
        end
      end
    end
  end

  test "a body dripped in slowly is cut off when the upload's time is up in all, though no one read is slow" do
    bytes = "binary\x00".b
    with_fake_monotonic_clock do |advance, _|
      dripped = Class.new(Input) do
        define_method(:read) do |size = nil, buffer = nil|
          advance.call(20.0)
          super(1, buffer)
        end
      end
      with_binding do
        ForgeFiles::Session.start(@call, :push, bytes.bytesize, Digest::SHA256.hexdigest(bytes)) do |session|
          input = dripped.new(bytes)
          status = nil
          report = Sync { assert_error_reported(RuntimeError) { status = raw_upload(forge_headers("push", session.id), input, bytes.bytesize) } }

          assert_equal 422, status
          assert_equal 3, input.reads, "cut off once the fake clock reached UPLOAD_WITHIN"
          assert_includes report.error.message, "Timeout::Error"
          assert_raises(Errno::ENOENT) { session.open }
        end
      end
    end
  end

  test "an upload whose time is already up reads nothing and times out" do
    bytes = "binary\x00".b
    with_binding do
      ForgeFiles::Session.start(@call, :push, bytes.bytesize, Digest::SHA256.hexdigest(bytes)) do |session|
        input = Input.new(bytes)
        assert_raises(Timeout::Error) { session.store(input, within: 0) { flunk "checked a body never read" } }
        assert_equal 0, input.reads
        assert_raises(Errno::ENOENT) { session.open }
      end
    end
  end

  class Input < StringIO
    attr_reader :reads
    def initialize(bytes)
      super(bytes.b)
      @reads = 0
    end

    def read(size = nil, buffer = nil)
      @reads += 1
      raise "unbounded rack.input read" unless size&.between?(1, ForgeFiles::CHUNK_BYTES)

      super
    end
  end

  private
    def assert_unread(status, headers, bytes)
      body = Input.new(bytes)
      assert_equal status, raw_upload(headers, body, bytes.bytesize)
      assert_equal 0, body.reads
    end

    def raw_upload(headers, input, size, type: "application/octet-stream", path: "/agent/uploads")
      env = Rack::MockRequest.env_for(path, method: "POST")
      headers.each { |key, value| env["HTTP_#{key.upcase.tr('-', '_')}"] = value }
      response = Rails.application.call(env.merge("CONTENT_TYPE" => type,
        "CONTENT_LENGTH" => size.to_s, "rack.input" => input))
      response[2].close if response[2].respond_to?(:close)
      response[0]
    end

    def with_fake_monotonic_clock(start = 100.0)
      clock_mutex = Mutex.new
      now = start
      original_clock = Process.method(:clock_gettime)
      Process.define_singleton_method(:clock_gettime) do |clock_id, unit = :float_second|
        if clock_id == Process::CLOCK_MONOTONIC && unit == :float_second
          clock_mutex.synchronize { now }
        else
          original_clock.call(clock_id, unit)
        end
      end
      yield(->(delta) { clock_mutex.synchronize { now += delta } }, -> { clock_mutex.synchronize { now } })
    ensure
      Process.define_singleton_method(:clock_gettime, original_clock) if original_clock
    end

    def with_binding(agent = @conversation.agent)
      with_setting(:pi_durable, :forge_files, { agent_id: agent.id, workspace_id: agent.workspace_id }) { yield }
    end

    def forge_headers(mode, transfer)
      rails_bearer.merge("X-Forge-Mode" => mode, "X-Forge-Transfer" => transfer,
        "X-Forge-Actor" => @user.id.to_s, "X-Forge-Agent" => @conversation.agent_id.to_s,
        "X-Forge-Conversation" => @conversation.durable_id, "X-Forge-Task" => @call.task_id, "X-Forge-Call" => @call.call_id)
    end
end
