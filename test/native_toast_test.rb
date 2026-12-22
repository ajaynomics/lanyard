require "test_helper"

# Review, 2026-12: on the web an alert flash stays until closed, but in the
# phone app every flash was a toast gone after four seconds, alerts too. The
# page now tells the app's toast (NoticeComponent) which kind each flash is,
# and an alert stays until tapped; a notice keeps its timer. The Swift is
# compiled only on the build Mac, so this reads the source.
class NativeToastTest < ActiveSupport::TestCase
  def source(path) = Rails.root.join(path).read

  test "the page's toast says which kind of flash it shows" do
    native = source("app/javascript/native.js")
    assert_match(/application\.register\("bridge--toast", ToastController\)/, native, "the app's own toast controller")
    assert_match(/controllers\.filter\(.*bridge--toast/, native, "in place of Bridge Components' toast, which sends only the words")
    toast = source("app/javascript/native/toast_controller.js")
    assert_match(/static component = "toast"/, toast)
    assert_match(/this\.send\("show", \{ message: .*, kind: this\.element\.dataset\.kind \}/, toast)
    assert_match(/kind: kind/, source("app/views/layouts/_flash.html.erb"), "each flash names its kind")
  end

  test "an alert stays until tapped, and only a notice goes by itself" do
    swift = source("ios/Phone/Bridge/NoticeComponent.swift")
    assert_match(/let kind: String\?/, swift, "an older page sends no kind: a notice")
    assert_match(/if notice\.kind == "alert" \{\s*label\.staysUntilTapped\(\)\s*return\s*\}/, swift, "an alert has no timer")
    assert_match(/UITapGestureRecognizer/, swift)
    assert_match(/override func accessibilityActivate\(\) -> Bool/, swift, "VoiceOver closes it too")
  end
end
