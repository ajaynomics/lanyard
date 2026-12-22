require "test_helper"

class MailIdler::WatchTest < ActiveSupport::TestCase
  FakeBox = Struct.new(:key)

  test "stop reports unexpected errors from disconnect by class only without leaking message or cause" do
    watch = MailIdler::Watch.new(FakeBox.new("install"))
    imap = Object.new
    imap.define_singleton_method(:disconnect) do
      begin
        raise ArgumentError, "inner-canary-cause"
      rescue ArgumentError
        raise NoMethodError, "canary-disconnect-detail"
      end
    end
    watch.instance_variable_set(:@imap, imap)

    log = StringIO.new
    Rails.logger.broadcast_to(capture = ActiveSupport::Logger.new(log))
    report = assert_error_reported(RuntimeError) { watch.stop }

    assert_nil watch.instance_variable_get(:@imap)
    assert_equal true, report.handled
    assert_equal :error, report.severity
    assert_equal({ component: "mail_idler", box: "install" }, report.context.slice(:component, :box))
    assert_nil report.error.cause
    assert_includes report.error.message, "NoMethodError"
    assert_not_includes report.error.message, "canary-disconnect-detail"
    assert_not_includes report.error.message, "inner-canary-cause"
    assert_includes log.string, "NoMethodError"
    assert_not_includes log.string, "canary-disconnect-detail"
    assert_not_includes log.string, "inner-canary-cause"
  ensure
    Rails.logger.stop_broadcasting_to(capture) if capture
  end

  test "stop ignores expected unreachable disconnect errors while still clearing the connection" do
    watch = MailIdler::Watch.new(FakeBox.new("install"))
    imap = Object.new
    imap.define_singleton_method(:disconnect) { raise IOError, "closed stream" }
    watch.instance_variable_set(:@imap, imap)

    assert_no_error_reported { watch.stop }

    assert_nil watch.instance_variable_get(:@imap)
  end
end
