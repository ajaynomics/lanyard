require "test_helper"
require "open3"
require "tmpdir"

# An install's own site is config/routes/site.rb (its pages, prices, Terms and
# Privacy), drawn where the file is there. Without it the app still boots
# (test/views/sign_in_footer_test.rb: its sign-in page then links no prices).
class SiteRoutesTest < ActionDispatch::IntegrationTest
  test "without config/routes/site.rb the app boots, with no site routes" do
    Dir.mktmpdir do |dir|
      FileUtils.cp_r(%w[ Gemfile Gemfile.lock Rakefile config.ru app bin config db lib vendor ].map { Rails.root.join(it) }.select(&:exist?), dir)
      # Agent reads the sidecar's tool list as it loads (Agent::SIDECAR_TOOLS), and CI loads every class at boot.
      FileUtils.mkdir_p(File.join(dir, "agent"))
      FileUtils.cp(Rails.root.join("agent/own-tools.json"), File.join(dir, "agent"))
      FileUtils.rm_f(File.join(dir, "config/routes/site.rb"))
      env = { "RAILS_ENV" => "test", "BUNDLE_GEMFILE" => File.join(dir, "Gemfile") }
      code = "puts Rails.application.routes.routes.map { it.defaults[:controller] }.grep(/_pages\\z/).size"
      output, status = Open3.capture2e(env, "bin/rails", "runner", code, chdir: dir)

      assert status.success?, output
      assert_equal "0", output.lines.last.strip
    end
  end
end
