require "test_helper"
require "open3"
require_relative "test_helpers/zip_test_helper"
require "yaml"

# The push-signing check needs Apple's codesign and a real exported .ipa, so it
# is proved on the build Mac against real exports (ios/TESTFLIGHT.md). Here:
# the procedure checks the very .ipa it uploads, before uploading it, and the
# check refuses what it cannot read.
class NativePushEntitlementTest < ActiveSupport::TestCase
  include ZipTestHelper
  CHECK = Rails.root.join("ios/bin/check-push-entitlement")

  test "the TestFlight build signs the phone app with push" do
    setting = Rails.root.join("ios/TestFlight.xcconfig").read[/^PHONE_ENTITLEMENTS *=(.*)$/, 1].to_s.strip
    assert_equal "Phone/Push.entitlements", setting, "a TestFlight build without it has no push"
    assert_includes Rails.root.join("ios", setting).read, "<key>aps-environment</key>"
  end

  test "a TestFlight build never takes the simulator's bundle id, and stops until the install sets its own" do
    spec = YAML.safe_load_file(Rails.root.join("ios/project.testflight.yml"))
    assert_not spec.fetch("settings:REPLACE").fetch("base").key?("PHONE_BUNDLE_ID"), "project.yml's simulator id would reach the build"
    assert_equal "", Rails.root.join("ios/TestFlight.xcconfig").read[/^PHONE_BUNDLE_ID *=(.*)$/, 1].to_s.strip
    check = spec.dig("targets", "LanyardPhone", "preBuildScripts").first.fetch("script")
    assert_includes check, %([ -n "$PHONE_BUNDLE_ID" ] || { echo "error: set PHONE_BUNDLE_ID to the install's App ID registered at Apple)
  end

  test "the procedure exports an .ipa, checks that file, and only then uploads it" do
    procedure = Rails.root.join("ios/TESTFLIGHT.md").read[/xcodebuild -exportArchive.*?^```/m]
    export = procedure.index("xcodebuild -exportArchive")
    check = procedure.index('bin/check-push-entitlement "$IPA" || exit 1')
    upload = procedure.index('xcrun altool --upload-app --type ios --file "$IPA"')
    assert check && upload, procedure
    assert export < check && check < upload, "the check must sit between the export and the upload"
    assert_includes Rails.root.join("ios/ExportOptions-testflight.plist").read, "<string>export</string>",
      "an export with destination upload sends the .ipa before anything can check it"
  end

  # Every signed app and extension in the .ipa is read from its signature, as
  # Apple's codesign gives it (here a stand-in that prints each bundle's
  # entitlements file), printed for the receipt, and held to distribution
  # signing: the phone app must have production push; any other target with
  # push must have production too, and none may be debuggable.
  test "it reads and prints every signed target's entitlements, and refuses any with development push or debugging" do
    ok = { "LanyardPhone.app" => { "aps-environment" => "production", "get-task-allow" => "false" },
           "LanyardPhone.app/Watch/LanyardWatch.app" => { "get-task-allow" => "false" },
           "LanyardPhone.app/PlugIns/Notices.appex" => { "aps-environment" => "production", "get-task-allow" => "false" } }
    out, error, status = check_ipa(ok)
    assert status.success?, error
    %w[ LanyardPhone.app LanyardWatch.app Notices.appex ].each { assert_match(/^== .*#{Regexp.escape(it)}$/, out) }
    assert_match "aps-environment=production", out
    assert_match "Push signing passed for 3 signed targets", out

    { "LanyardPhone.app/Watch/LanyardWatch.app" => { "aps-environment" => "development", "get-task-allow" => "false" },
      "LanyardPhone.app/PlugIns/Notices.appex" => { "get-task-allow" => "true" },
      "LanyardPhone.app" => { "get-task-allow" => "false" } }.each do |target, entitlements|
      _out, error, status = check_ipa(ok.merge(target => entitlements))
      assert_equal 1, status.exitstatus, target
      assert_includes error, File.basename(target)
      assert_includes error, "Stop before uploading."
    end
  end

  # #82: a priority notice is time-sensitive, which iOS lets through a Focus
  # only for an app signed with Apple's Time Sensitive entitlement. Without
  # it the notice still arrives, as active, so the check says so and goes on.
  test "the push entitlements ask for time-sensitive notices, and the check says whether the signed app has them" do
    entitlements = Rails.root.join("ios/Phone/Push.entitlements").read
    assert_match %r{<key>com\.apple\.developer\.usernotifications\.time-sensitive</key>\s*<true/>}, entitlements
    assert_match %r{<key>aps-environment</key>}, entitlements

    key = "com.apple.developer.usernotifications.time-sensitive"
    signed = { "aps-environment" => "production", "get-task-allow" => false }
    out, error, status = check_ipa({ "LanyardPhone.app" => signed.merge(key => true) })
    assert status.success?, error
    assert_match "LanyardPhone.app: time-sensitive=true", out
    assert_empty error

    [ [ signed, "missing" ], [ signed.merge(key => "true"), "missing" ], [ signed.merge(key => false), "false" ] ].each do |values, diagnostic|
      out, error, status = check_ipa({ "LanyardPhone.app" => values })
      assert status.success?, error
      assert_match "LanyardPhone.app: time-sensitive=#{diagnostic}", out
      assert_includes error, "priority notices arrive as active"
    end
  end

  test "it refuses a missing or unreadable .ipa, and wrong arguments" do
    Dir.mktmpdir do |folder|
      _out, error, status = Open3.capture3(CHECK.to_s, File.join(folder, "absent.ipa"))
      assert_equal 1, status.exitstatus
      assert_includes error, "No exported .ipa"

      File.write(broken = File.join(folder, "broken.ipa"), "not a zip")
      _out, error, status = Open3.capture3(CHECK.to_s, broken)
      assert_equal 1, status.exitstatus
      assert_includes error, "Cannot unpack"
    end

    _out, error, status = Open3.capture3(CHECK.to_s)
    assert_equal 1, status.exitstatus
    assert_includes error, "Usage: check-push-entitlement <exported .ipa>"
  end

  private
    # An .ipa of stand-in bundles, each with the entitlements its signature
    # holds, and stand-in codesign and plutil on PATH that read them.
    def check_ipa(targets)
      Dir.mktmpdir do |folder|
        targets.each do |path, entitlements|
          FileUtils.mkdir_p(bundle = File.join(folder, "Payload", path))
          entries = entitlements.map do |key, value|
            xml = case value
            when true, false then "<#{value}/>"
            else "<string>#{ERB::Util.html_escape(value)}</string>"
            end
            "<key>#{ERB::Util.html_escape(key)}</key>#{xml}"
          end
          File.write(File.join(bundle, "signed-entitlements"), %(<plist version="1.0"><dict>#{entries.join}</dict></plist>))
        end
        bin = File.join(folder, "bin")
        FileUtils.mkdir_p(bin)
        File.write(File.join(bin, "codesign"), "#!/bin/sh\nfor last; do :; done\ncat \"$last/signed-entitlements\"\n")
        File.write(File.join(bin, "plutil"), <<~'PYTHON')
          #!/usr/bin/env python3
          import plistlib
          import sys

          _, mode, key, format, *options, path = sys.argv
          assert mode == "-extract" and format == "raw"
          with open(path, "rb") as file:
              entitlements = plistlib.load(file)
          key = key.replace(r"\.", ".")
          if key not in entitlements:
              sys.exit(1)
          value = entitlements[key]
          if options == ["-expect", "bool", "-o", "-"]:
              if type(value) is not bool:
                  sys.exit(1)
          else:
              assert options == ["-o", "-"]
          print(str(value).lower() if type(value) is bool else value)
        PYTHON
        File.chmod(0o755, File.join(bin, "codesign"), File.join(bin, "plutil"))
        ipa = File.join(folder, "Lanyard.ipa")
        zip(ipa, folder, "Payload")
        Open3.capture3({ "PATH" => "#{bin}:#{ENV['PATH']}" }, CHECK.to_s, ipa)
      end
    end
end
