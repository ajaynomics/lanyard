require "test_helper"
require "open3"
require "tmpdir"

# An install's own pages are config/routes/site.rb (its Terms and Privacy), drawn
# unconditionally at boot. Missing it fails the boot loudly.
class SiteRoutesTest < ActionDispatch::IntegrationTest
  test "without config/routes/site.rb the boot fails loudly" do
    Dir.mktmpdir do |dir|
      FileUtils.cp_r(%w[ Gemfile Gemfile.lock Rakefile config.ru app bin config db lib vendor ].map { Rails.root.join(it) }.select(&:exist?), dir)
      # Agent reads the sidecar's tool list as it loads (Agent::SIDECAR_TOOLS), and CI loads every class at boot.
      FileUtils.mkdir_p(File.join(dir, "agent"))
      FileUtils.cp(Rails.root.join("agent/own-tools.json"), File.join(dir, "agent"))
      FileUtils.rm_f(File.join(dir, "config/routes/site.rb"))
      env = { "RAILS_ENV" => "test", "BUNDLE_GEMFILE" => File.join(dir, "Gemfile") }
      code = "puts Rails.application.routes.routes.map { it.defaults[:controller] }.grep(/_pages\\z/).size"
      output, status = Open3.capture2e(env, "bin/rails", "runner", code, chdir: dir)

      assert_not status.success?, "expected boot to fail when config/routes/site.rb is missing"
      assert_match(/site\.rb/, output)
    end
  end
end
