require "test_helper"

# A Watch asking for a token while the phone's app ran sent the ask both as a
# message and as a queued transfer, and the phone minted a token for each.
# The Swift is compiled only on the build Mac, so this reads the source.
class NativeWatchHandoffTest < ActiveSupport::TestCase
  def swift(path) = Rails.root.join("ios/#{path}.swift").read

  test "the Watch asks by message when the phone is reachable, and queues the ask only otherwise" do
    ask = swift("Watch/PhoneLink")[/private func ask\(\) \{.*?^    \}/m]
    assert_match(/guard session\.isReachable else \{ return queueAsk\(\) \}/, ask)
    assert_no_match(/transferUserInfo/, ask, "never both at once")
    assert_match(/errorHandler: \{ @Sendable error in.*?Task \{ @MainActor in.*?self\.queueAsk\(\)/m, ask, "a failed message falls back")
  end

  test "a token arriving cancels the Watch's queued asks" do
    received = swift("Watch/PhoneLink")[/private func received\(.*?^    \}/m]
    assert_match(/outstandingUserInfoTransfers where TokenHandoff\(transfer\.userInfo\)\?\.kind == "ask".*?transfer\.cancel\(\)/m, received)
  end

  test "the phone ignores a queued ask that lands just after it handed a token over" do
    handoff = swift("Phone/WatchHandoff")
    asked = handoff[/private func asked\(by name: String\) \{.*?^    \}/m]
    assert_match(/Date\(\)\.timeIntervalSince\(handedOverAt\) < Self\.lateAsk.*?return/m, asked)
    assert_equal 2, handoff.scan("handedOverAt = Date()").size, "after a transfer and after a reply"
  end
end
