require "test_helper"
require "open3"
require_relative "../test_helpers/agent_test_helper"

class FramesUnderLoadTest < ActiveSupport::TestCase
  include AgentTestHelper

  # A test's own transaction would be the open one this file looks for.
  self.use_transactional_tests = false
  # How long a thread may take to get somewhere on a busy host; a passing run never waits it out.
  WAIT = 15

  teardown do
    @user&.destroy!
    remove_sidecar_settings
  end

  test "nine runs stream while a SQLite write holds the lock past the primary's wait" do
    Dir.mktmpdir("frames-under-load") do |directory|
      database = File.join(directory, "frames.sqlite3")
      # A SQLite query cached in this process would be invalid on a PostgreSQL test connection.
      env = { "DATABASE_URL" => "sqlite3:#{database}", "PRIMARY_DATABASE_URL" => nil, "SCHEMA" => nil }
      output, status = Open3.capture2e(env, RbConfig.ruby, "bin/rails", "test", "test/support/frames_under_load_check.rb", chdir: Rails.root)
      assert status.success?, output
      assert_match(/1 runs, [1-9]\d* assertions, 0 failures, 0 errors, 0 skips/, output)
    end
  end

  # A send's acknowledgement settled the thread as working inside its own
  # write transaction, so SQLite's one write lock was held while the status
  # rendered and went out, and every frame and write meanwhile waited on it.
  test "a send's status goes out after its write commits, while other runs stream and another connection writes" do
    install_sidecar_settings
    @user = create_user(name: "Frames Load", email: "frames-load@example.com")
    agent = @user.agents.sole
    sender = create_conversation(agent, durable_id: "12")
    streaming = [ 20, 21 ].map { create_conversation(agent, durable_id: it.to_s) }
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return(status: 202, body: { id: 61 }.to_json)
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [], cursor: nil }.to_json)

    # Another connection writes while each broadcast goes out.
    writes, written = Thread::Queue.new, Thread::Queue.new
    writer = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        while writes.pop
          written << begin
            User.where(id: @user.id).update_all(updated_at: Time.current)
            nil
          rescue ActiveRecord::StatementTimeout => error
            error
          end
        end
      end
    end
    broadcasts = Thread::Queue.new
    Turbo::StreamsChannel.define_singleton_method(:broadcast_stream_to) do |*, content:|
      open = ActiveRecord::Base.connection_pool.with_connection(&:transaction_open?)
      writes << true
      broadcasts << { content: content, open: open, written: written.pop(timeout: WAIT) }
    end

    runs = streaming.map do |conversation|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          Conversation.find(conversation.id).receive_frame(seq: 1, busy: true, tail: "Working on it", failure: nil)
        end
      end
    end
    runs << Thread.new { ActiveRecord::Base.connection_pool.with_connection { Conversation.find(sender.id).submit("Hello", request_id: "load-1") } }
    runs.each { assert it.join(WAIT), "a frame or the send did not finish" }
    runs.each(&:value)

    seen = Array.new(broadcasts.size) { broadcasts.pop }
    assert seen.any? { it[:content].include?(%(target="#{ActionView::RecordIdentifier.dom_id(sender, :status)}")) }, "the send's status never went out"
    assert seen.any? { it[:content].include?("Working on it") }, "no frame went out"
    assert_empty seen.select { it[:open] }.map { it[:content].first(120) }, "a broadcast went out inside an open write transaction"
    assert_equal [ nil ] * seen.size, seen.map { it[:written] }, "another connection's write waited on a broadcast"
    assert_equal [ "running" ] * 3, [ sender, *streaming ].map { it.reload.status }
  ensure
    Turbo::StreamsChannel.singleton_class.remove_method(:broadcast_stream_to) if Turbo::StreamsChannel.singleton_class.method_defined?(:broadcast_stream_to, false)
    writes&.<< false
    if writer && !writer.join(WAIT)
      writer.kill
      raise "writer thread did not stop after #{WAIT}s" unless $!
    end
  end
end
