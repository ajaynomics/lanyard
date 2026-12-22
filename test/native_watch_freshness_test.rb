require "test_helper"

# The Watch's list and thread stayed as they were when the Watch was raised
# again, or a notice arrived while the app was open, until Refresh was tapped,
# and a thread had no Refresh at all. The Swift is compiled only on the build
# Mac, so this reads the source.
class NativeWatchFreshnessTest < ActiveSupport::TestCase
  def swift(name) = Rails.root.join("ios/Watch/#{name}.swift").read

  test "the inbox loads again when the Watch wakes and when a notice arrives while it is open" do
    inbox = swift("InboxView")
    assert_match(/\.onChange\(of: scenePhase\).*?phase == \.active.*?inbox\.refresh\(\)/m, inbox)
    assert_match(/\.onChange\(of: desk\.arrivals\).*?inbox\.refresh\(\)/m, inbox)
    will_present = swift("NoticeDesk")[/willPresent notification.*?^    \}/m]
    assert_match(/Task \{ @MainActor in.*?self\.arrivals \+= 1.*?done\.call\(\)/m, will_present)
  end

  test "a thread loads again when it shows, when the Watch wakes and on Refresh" do
    thread = swift("ThreadView")
    assert_includes thread, ".task { await load() }"
    assert_match(/\.onChange\(of: scenePhase\).*?phase == \.active.*?self\.load\(\)/m, thread)
    assert_match(/Button\(loading \? "Loading…" : "Refresh"\)/, thread)
  end
end
