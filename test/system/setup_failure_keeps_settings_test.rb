require "application_system_test_case"
require_relative "connectors_test"

# A system test whose setup fails before it saves a setting must not put back
# nothing in its place: in CI run 10416 ConnectorsTest's sign-in failed first,
# its teardown set config.x.app to nil, and the 52 tests after it in that
# worker failed on config.x.app[:url].
class SetupFailureKeepsSettingsTest < ActiveSupport::TestCase
  test "the connectors tests leave the app's settings as they found them when their sign-in fails" do
    before = Rails.application.config.x.app.dup
    test = ConnectorsTest.new("test_a_connector_for_one_conversation_only")
    test.define_singleton_method(:sign_in_via_ajent) { raise Capybara::ExpectationNotMet, "the stream did not connect" }
    test.define_singleton_method(:take_failed_screenshot) { }

    assert_raises(Capybara::ExpectationNotMet) { test.run_callbacks(:setup) }
    test.run_callbacks(:teardown)

    assert_equal before, Rails.application.config.x.app
  ensure
    Rails.application.config.x.app = before
  end
end
