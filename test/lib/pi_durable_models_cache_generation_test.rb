require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class PiDurableModelsCacheGenerationTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup { install_sidecar_settings }
  teardown { remove_sidecar_settings }

  # A deploy's swap leaves no socket for a moment (bin/agent-container): no error, the socket-unavailable key suffix.
  test "missing unix socket keeps the socket-unavailable key suffix and reports nothing" do
    with_setting(:pi_durable, :sidecar_url, "unix:///tmp/missing-pi-durable-test.sock") do
      assert_no_error_reported do
        assert_equal "socket-unavailable", DurableAssistants::PiDurable::Client.new.models_cache_generation
      end
    end
  end

  test "invalid sidecar configuration reports the Client::Error and returns nil" do
    with_setting(:pi_durable, :sidecar_url, "http://[bad") do
      report = assert_error_reported(DurableAssistants::PiDurable::Client::Error) do
        assert_nil DurableAssistants::PiDurable::Client.new.models_cache_generation
      end

      assert report.handled
    end
  end
end
