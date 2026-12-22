require "application_system_test_case"

# Action Cable runs connection and subscription callbacks on its own worker
# pool, outside Capybara's HTTP request counter. A cable job still running
# after ActiveRecord::TestFixtures unpins the test's connection checks out an
# unpinned connection on its own database backend. Teardown drains the cable
# worker pool before super hands off to rollback and unpin_connection!.
class CableDrainTest < ApplicationSystemTestCase
  test "teardown drains Action Cable's worker pool before unpin_connection!" do
    entered = Queue.new
    release = Queue.new
    gate = Mutex.new
    released = false
    unblock = -> {
      gate.synchronize do
        next if released
        released = true
        release << true
      end
    }

    cable_finished = false
    drained_at_unpin = nil
    shutdown_at_unpin = nil
    cable_worker_pool = nil
    cable_connection = nil
    db_pool = ActiveRecord::Base.connection_pool

    subscribing = Class.new(ApplicationSystemTestCase) do
      def self.name = "SubscribingTest"

      define_method(:test_holds_a_subscription) do
        sign_in_via_ajent
        assert_selector "turbo-cable-stream-source[connected]", visible: :all

        user = User.find_by!(oidc_sub: "42") # tenancy-ok: the person this test signed in
        cable_worker_pool = ActionCable.server.websocket_server.worker_pool
        cable_connection = ActionCable.server.connections.sole

        armed = true
        cable_connection.define_singleton_method(:handle_incoming) do |payload|
          should_gate = gate.synchronize { armed.tap { armed = false } }
          if should_gate
            entered << true
            release.pop
            super(payload)
            cable_finished = true
          else
            super(payload)
          end
        end

        cable_worker_pool.executor.define_singleton_method(:wait_for_termination) do |*args|
          unblock.call
          super(*args)
        end

        stream = Turbo::StreamsChannel.signed_stream_name([ user, :connectors ])
        page.execute_script(<<~JS, stream)
          const source = document.createElement("turbo-cable-stream-source")
          source.setAttribute("channel", "Turbo::StreamsChannel")
          source.setAttribute("signed-stream-name", arguments[0])
          document.body.appendChild(source)
        JS

        assert entered.pop(timeout: 10), "expected Action Cable worker pool to start handling the subscription"
      end

      teardown { OmniAuth.config.mock_auth[:ajent] = nil }
    end
    Minitest::Runnable.runnables.delete(subscribing)

    db_pool.define_singleton_method(:unpin_connection!) do
      if cable_worker_pool
        drained_at_unpin = cable_finished
        shutdown_at_unpin = cable_worker_pool.executor.shutdown?
        unblock.call
      end
      super()
    end

    result = begin
      subscribing.new("test_holds_a_subscription").run
    ensure
      unblock.call
      db_pool.singleton_class.remove_method(:unpin_connection!) if db_pool.singleton_class.method_defined?(:unpin_connection!, false)
      cable_worker_pool&.executor&.singleton_class&.remove_method(:wait_for_termination) if cable_worker_pool&.executor&.singleton_class&.method_defined?(:wait_for_termination, false)
      cable_connection&.singleton_class&.remove_method(:handle_incoming) if cable_connection&.singleton_class&.method_defined?(:handle_incoming, false)
      cable_worker_pool&.executor&.wait_for_termination(5) if cable_worker_pool&.stopping?
    end

    assert_empty result.failures.map(&:message)
    assert drained_at_unpin, "Action Cable worker pool was still running when unpin_connection! ran"
    assert shutdown_at_unpin, "Action Cable worker pool had not drained before unpin_connection! ran"
  end

  test "teardown raises if Action Cable's worker pool does not drain in time" do
    entered = Queue.new
    release = Queue.new
    gate = Mutex.new
    released = false
    unblock = -> {
      gate.synchronize do
        next if released
        released = true
        release << true
      end
    }

    cable_worker_pool = nil
    cable_connection = nil
    saved_wait = Capybara.default_max_wait_time

    stuck = Class.new(ApplicationSystemTestCase) do
      def self.name = "StuckCableTest"

      define_method(:test_never_finishes) do
        sign_in_via_ajent
        assert_selector "turbo-cable-stream-source[connected]", visible: :all

        user = User.find_by!(oidc_sub: "42") # tenancy-ok: the person this test signed in
        cable_worker_pool = ActionCable.server.websocket_server.worker_pool
        cable_connection = ActionCable.server.connections.sole

        armed = true
        cable_connection.define_singleton_method(:handle_incoming) do |payload|
          should_gate = gate.synchronize { armed.tap { armed = false } }
          if should_gate
            entered << true
            release.pop
          end
          super(payload)
        end

        stream = Turbo::StreamsChannel.signed_stream_name([ user, :connectors ])
        page.execute_script(<<~JS, stream)
          const source = document.createElement("turbo-cable-stream-source")
          source.setAttribute("channel", "Turbo::StreamsChannel")
          source.setAttribute("signed-stream-name", arguments[0])
          document.body.appendChild(source)
        JS

        assert entered.pop(timeout: 10), "expected Action Cable worker pool to start handling the subscription"
        Capybara.default_max_wait_time = 0.01
      end

      teardown { OmniAuth.config.mock_auth[:ajent] = nil }
    end
    Minitest::Runnable.runnables.delete(stuck)

    result = begin
      stuck.new("test_never_finishes").run
    ensure
      Capybara.default_max_wait_time = saved_wait
      unblock.call
      cable_connection&.singleton_class&.remove_method(:handle_incoming) if cable_connection&.singleton_class&.method_defined?(:handle_incoming, false)
      cable_worker_pool&.executor&.wait_for_termination(5) if cable_worker_pool&.stopping?
    end

    assert_equal [ "Action Cable workers still running after 0.01s" ], result.failures.map { it.error.message }
  end
end
