require "test_helper"
require "open3"
require "yaml"

class NativeManualArchiveTest < ActiveSupport::TestCase
  test "the opt-in Release spec selects one identity and a different profile for each existing target" do
    spec = YAML.safe_load_file(Rails.root.join("ios/project.manual-archive.yml"))
    assert_equal [ "project.testflight.yml" ], spec.fetch("include")
    assert_equal "LanyardManualArchive", spec.fetch("name")
    assert_equal %w[ LanyardPhone LanyardWatch ], spec.fetch("targets").keys
    { "LanyardPhone" => "$(LANYARD_PHONE_PROFILE)", "LanyardWatch" => "$(LANYARD_WATCH_PROFILE)" }.each do |name, profile|
      assert_equal({ "settings" => { "configs" => { "Release" => {
        "CODE_SIGN_STYLE" => "Manual", "CODE_SIGN_IDENTITY" => "$(LANYARD_ARCHIVE_IDENTITY)",
        "PROVISIONING_PROFILE_SPECIFIER" => profile
      } } } }, spec.fetch("targets").fetch(name))
    end

    default = YAML.safe_load_file(Rails.root.join("ios/project.testflight.yml"))
    assert_equal "Automatic", default.dig("settings:REPLACE", "base", "CODE_SIGN_STYLE")
    simulator = YAML.safe_load_file(Rails.root.join("ios/project.yml"))
    assert_equal "$(PHONE_BUNDLE_ID).watchkitapp", simulator.dig("targets", "LanyardWatch", "settings", "base", "PRODUCT_BUNDLE_IDENTIFIER")
    assert_equal "$(PHONE_BUNDLE_ID)", simulator.dig("targets", "LanyardWatch", "info", "properties", "WKCompanionAppBundleIdentifier")
  end

  test "the archive producer honours independently approved pins and emits only the fixed archive command" do
    output, status = Open3.capture2e("python3", "-B", "ios/test/archive_manual_test.py", chdir: Rails.root)
    assert status.success?, output
  end
end
