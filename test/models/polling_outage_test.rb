require "test_helper"

class PollingOutageTest < ActiveSupport::TestCase
  setup do
    @original_cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new
    @outage = PollingOutage.new("test_poll")
  end

  teardown do
    Rails.cache = @original_cache
  end

  test "an outage that begins late in a second rides out the full five minutes" do
    started = Time.utc(2026, 11, 8, 12, 0, 0, 990_000)

    travel_to(started, with_usec: true) do
      assert_no_error_reported do
        assert_equal false, @outage.ride_out([ Net::OpenTimeout ]) { raise Net::OpenTimeout }
      end
    end

    # 4m 59.02s later: past the floored whole-second boundary, still inside FOR.
    travel_to(started + PollingOutage::FOR - 0.98.seconds, with_usec: true) do
      assert_no_error_reported do
        assert_equal false, @outage.ride_out([ Net::OpenTimeout ]) { raise Net::OpenTimeout }
      end
    end

    travel_to(started + PollingOutage::FOR, with_usec: true) do
      assert_error_reported(Net::OpenTimeout) do
        assert_equal false, @outage.ride_out([ Net::OpenTimeout ]) { raise Net::OpenTimeout }
      end
    end
  end

  test "one report across many polls while an outage lasts, then a single recovery line and a new report on a fresh outage" do
    started = Time.utc(2026, 11, 8, 12, 0, 0, 500_000)

    travel_to(started, with_usec: true) do
      assert_no_error_reported do
        assert_equal false, @outage.ride_out([ Net::OpenTimeout ]) { raise Net::OpenTimeout }
      end
    end

    travel_to(started + PollingOutage::FOR, with_usec: true) do
      report = assert_error_reported(Net::OpenTimeout) do
        assert_equal false, @outage.ride_out([ Net::OpenTimeout ]) { raise Net::OpenTimeout }
      end
      assert_equal true, report.handled
    end

    travel_to(started + PollingOutage::FOR + 1.minute, with_usec: true) do
      log = capture_log do
        assert_no_error_reported do
          assert_equal false, @outage.ride_out([ Net::OpenTimeout ]) { raise Net::OpenTimeout }
        end
      end
      assert_empty log
    end

    travel_to(started + PollingOutage::FOR + 2.minutes, with_usec: true) do
      log = capture_log do
        assert_no_error_reported do
          assert_equal false, @outage.ride_out([ Net::OpenTimeout ]) { raise Net::OpenTimeout }
        end
      end
      assert_empty log
    end

    recovered = started + PollingOutage::FOR + 3.minutes
    travel_to(recovered, with_usec: true) do
      log = capture_log do
        assert_equal true, @outage.ride_out([ Net::OpenTimeout ]) { :ok }
      end
      assert_match(/polling_outage\/test_poll: recovered/, log)
      assert_empty capture_log { assert_equal true, @outage.ride_out([ Net::OpenTimeout ]) { :ok } }
    end

    travel_to(recovered + 1.minute, with_usec: true) do
      assert_no_error_reported do
        assert_equal false, @outage.ride_out([ Net::OpenTimeout ]) { raise Net::OpenTimeout }
      end
    end

    travel_to(recovered + 1.minute + PollingOutage::FOR - 1.second, with_usec: true) do
      assert_no_error_reported do
        assert_equal false, @outage.ride_out([ Net::OpenTimeout ]) { raise Net::OpenTimeout }
      end
    end

    travel_to(recovered + 1.minute + PollingOutage::FOR, with_usec: true) do
      assert_error_reported(Net::OpenTimeout) do
        assert_equal false, @outage.ride_out([ Net::OpenTimeout ]) { raise Net::OpenTimeout }
      end
    end
  end

  test "non-transient errors still raise at once without riding out" do
    assert_raises(ArgumentError) do
      @outage.ride_out([ Net::OpenTimeout ]) { raise ArgumentError, "bug" }
    end
  end

  test "direct report and recover cycle reports once across repeated failures and again after recovery" do
    t0 = Time.utc(2026, 11, 8, 13, 0, 0)

    travel_to(t0) do
      assert_error_reported(RuntimeError) { assert @outage.report(RuntimeError.new("down")) }
      assert_empty capture_log { assert_no_error_reported { refute @outage.report(RuntimeError.new("down")) } }
    end

    travel_to(t0 + 2.minutes) do
      assert_match(/polling_outage\/test_poll: recovered/, capture_log { assert @outage.recover })
      assert_empty capture_log { refute @outage.recover }
    end

    travel_to(t0 + 3.minutes) do
      assert_error_reported(RuntimeError) { assert @outage.report(RuntimeError.new("down again")) }
    end
  end

  test "context passed at initialize is included on reports" do
    scoped = PollingOutage.new("scoped_poll", context: { concourse_agent_id: 7, agent_id: 3 })
    started = Time.utc(2026, 11, 8, 14, 0, 0)

    travel_to(started) do
      assert_no_error_reported { scoped.ride_out([ Net::OpenTimeout ]) { raise Net::OpenTimeout } }
    end

    travel_to(started + PollingOutage::FOR) do
      report = assert_error_reported(Net::OpenTimeout) { scoped.ride_out([ Net::OpenTimeout ]) { raise Net::OpenTimeout } }
      assert_equal({ concourse_agent_id: 7, agent_id: 3, outage: "scoped_poll" }, report.context.slice(:concourse_agent_id, :agent_id, :outage))
    end
  end

  test "reported? is false initially and during a brief blip, true once reported, and false again after recover" do
    t0 = Time.utc(2026, 11, 8, 15, 0, 0)

    assert_not @outage.reported?

    travel_to(t0) do
      assert_no_error_reported { @outage.ride_out([ Net::OpenTimeout ]) { raise Net::OpenTimeout } }
      assert_not @outage.reported?
    end

    travel_to(t0 + PollingOutage::FOR) do
      assert_error_reported(Net::OpenTimeout) { @outage.ride_out([ Net::OpenTimeout ]) { raise Net::OpenTimeout } }
      assert_predicate @outage, :reported?
    end

    travel_to(t0 + PollingOutage::FOR + 1.minute) do
      assert @outage.recover
      assert_not @outage.reported?
    end
  end

  private
    def capture_log
      output = StringIO.new
      logger = ActiveSupport::Logger.new(output)
      Rails.logger.broadcast_to(logger)
      yield
      output.string
    ensure
      Rails.logger.stop_broadcasting_to(logger)
    end
end
