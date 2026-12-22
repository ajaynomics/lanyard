require "test_helper"
require "open3"

# Environment config runs before Zeitwerk, so a lib constant production.rb
# calls must be required there. Only a real production boot shows it: on
# 12 Dec the web container crash-looped on DurableAssistants::Email while every
# test, which boots the test environment, passed.
class ProductionBootTest < ActiveSupport::TestCase
  test "production boots and eager loads with outgoing mail configured" do
    env = { "RAILS_ENV" => "production", "SECRET_KEY_BASE_DUMMY" => "1", "MAIL__SMTP_ADDRESS" => "smtp.example.test",
            "MAIL__DOMAIN" => "example.test", "APP__URL" => "https://boot.example.test" }
    script = "Rails.application.eager_load!; puts ActionMailer::Base.smtp_settings[:address]"
    output, status = Open3.capture2e(env, "bin/rails", "runner", script, chdir: Rails.root.to_s)

    assert status.success?, "production failed to boot:\n#{output.lines.last(20).join}"
    assert_equal "smtp.example.test", output.lines.last.strip
  end
end
