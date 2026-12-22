require "test_helper"
require "open3"

# Production installs no development or test gems (the Dockerfile's
# BUNDLE_WITHOUT), so CI eager loads the app the same way: code that requires
# a gem only a development gem brings in fails here, not at deploy.
class CiProductionBootTest < ActiveSupport::TestCase
  BOOT = [ "env", "RAILS_ENV=production", "SECRET_KEY_BASE_DUMMY=1", "BUNDLE_WITHOUT=development:test",
    "bin/rails", "runner", "Rails.application.eager_load!" ].freeze

  test "the rails part eager loads the app in production without development and test gems" do
    assert_includes commands("rails"), BOOT
    assert_includes commands("all"), BOOT
    assert_not_includes commands("system"), BOOT
  end

  private
    def commands(part)
      script = <<~RUBY
        require "json"
        class CI
          def self.run(*, &block) = new.instance_eval(&block)
          def group(*, **, &block) = instance_eval(&block)
          def step(_title, *command) = puts(command.to_json)
          def success? = true
        end
        load(#{Rails.root.join("config/ci.rb").to_s.inspect})
      RUBY
      out, status = Open3.capture2e({ "CI_PART" => part, "CI_CHANGED_FROM" => "deadbeef" }, RbConfig.ruby, "-e", script)
      assert status.success?, out
      out.lines.map { JSON.parse(it) }
    end
end
