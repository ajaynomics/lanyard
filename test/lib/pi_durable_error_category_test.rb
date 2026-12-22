require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class PiDurableErrorCategoryTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup { install_sidecar_settings }
  teardown { remove_sidecar_settings }

  test "non-JSON error response keeps its HTTP status with nil category" do
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(status: 409, body: "<html>Conflict</html>")

    error = nil
    assert_no_error_reported do
      error = assert_raises(DurableAssistants::PiDurable::Client::Error) { DurableAssistants::PiDurable::Client.new.models }
    end

    assert_equal 409, error.status
    assert_nil error.category
  end

  # GlitchTip 2281: a sidecar not there (its socket gone, or nothing listening, as in a deploy) is one known kind,
  # Unavailable, still an Error; any other failure to connect stays a plain Error.
  test "a sidecar not there raises Unavailable; another connect failure stays a plain Error" do
    [ Errno::ENOENT, Errno::ECONNREFUSED ].each do |gone|
      stub_request(:get, "#{SIDECAR}/v1/models").to_raise(gone)
      error = assert_raises(DurableAssistants::PiDurable::Client::Unavailable, gone.name) { DurableAssistants::PiDurable::Client.new.models }
      assert_kind_of DurableAssistants::PiDurable::Client::Error, error
      assert_equal [ 503, nil ], [ error.status, error.category ]
    end

    [ Errno::EHOSTUNREACH, Errno::EACCES, Net::OpenTimeout, SocketError ].each do |other|
      stub_request(:get, "#{SIDECAR}/v1/models").to_raise(other)
      error = assert_raises(DurableAssistants::PiDurable::Client::Error, other.name) { DurableAssistants::PiDurable::Client.new.models }
      assert_equal DurableAssistants::PiDurable::Client::Error, error.class, other.name
    end
  end

  test "JSON error response keeps its HTTP status and error category" do
    stub_request(:get, "#{SIDECAR}/v1/models").to_return(status: 409, body: { error: "busy" }.to_json)

    error = assert_raises(DurableAssistants::PiDurable::Client::Error) { DurableAssistants::PiDurable::Client.new.models }

    assert_equal 409, error.status
    assert_equal "busy", error.category
  end
end
