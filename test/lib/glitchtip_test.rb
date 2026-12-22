require "test_helper"
require "open3"

# config/initializers/glitchtip.rb makes sentry-rails' Action Cable hooks
# public, as Rails 8.2 calls them directly. What a report holds is
# sentry-ruby's default (ConfigTest), with nothing of ours in between.
class GlitchtipTest < ActiveSupport::TestCase
  test "action cable extension exposes handle_open and handle_close as public methods" do
    ActionCable::Connection::Base
    assert Sentry::Rails::ActionCableExtensions::Connection.public_method_defined?(:handle_open)
    assert Sentry::Rails::ActionCableExtensions::Connection.public_method_defined?(:handle_close)
  end

  test "action cable extension raises on load if handle_open is missing from sentry-rails" do
    script = <<~'RUBY'
      require "bundler/setup"
      require "sentry/rails/action_cable"
      Sentry::Rails::ActionCableExtensions::Connection.remove_method(:handle_open)
      require_relative "config/environment"
      ActionCable::Connection::Base
    RUBY
    _output, error, status = Open3.capture3({ "RAILS_ENV" => "test" }, RbConfig.ruby, "-e", script, chdir: Rails.root)

    assert_not status.success?
    assert_includes error, "NameError"
    assert_includes error, "handle_open"
  end
end
