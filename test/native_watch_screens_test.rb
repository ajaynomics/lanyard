require "test_helper"

# What the Watch's screens do with an answer from Rails. The Swift is
# compiled only on the build Mac, so this reads the source.
class NativeWatchScreensTest < ActiveSupport::TestCase
  def swift(name) = Rails.root.join("ios/Watch/#{name}.swift").read

  # A card refused as changed still showed the old words, and offered nothing
  # but "Go back and refresh".
  test "a refused card shows the card Rails sent with the refusal, to answer again" do
    card = swift("CardView")
    assert_match(/@State private var card: Card/, card)
    assert_match(/if case \.refused\(_, let current\) = decided \{ card = current \}/, card)
    assert_match(/case \.decided, \.refused\(\.answeredOrExpired, _\):\s*EmptyView\(\)/, card, "a changed card is answered again")
  end

  # Earlier failing showed nothing, and an Earlier page arriving after a reload
  # sat above the new page.
  test "Earlier says why it failed, and its page is dropped after a reload" do
    thread = swift("ThreadView")
    earlier = thread[/private func loadEarlier\(.*?^    \}/m]
    assert_match(/let current = generation/, earlier)
    assert_match(/guard current == self\.generation else \{ return \}.*?earlierMessages =/m, earlier, "checked before it is used")
    assert_match(/case \.failed\(let reason\):\s*self\.earlierProblem = reason/, earlier)
    assert_match(/Couldn't load earlier\. \\\(earlierProblem\)/, thread)
    load = thread[/private func load\(\) async \{.*?^    \}/m]
    assert_match(/generation \+= 1.*?guard current == generation else \{ return \}.*?shown\.take/m, load)
  end

  # A notice's unconfirmed answer said "Open the card to check" but opened
  # nothing, and a notice's Reply replaced a composer already open for its
  # thread, losing the words typed there.
  test "an unconfirmed notice answer opens its card, and Reply keeps an open composer" do
    desk = swift("NoticeDesk")
    assert_match(/if case \.unconfirmed = outcome \{ await open\(route, toReply: false\) \}/, desk)
    assert_match(/private func open\(.*?\{\s*if toReply, composing == route\.conversationId \{ return \}/m, desk)
    assert_no_match(/Open the card to check/, desk)
    compose = swift("ComposeView")
    assert_match(/\.onAppear \{ desk\.composing = agent\.conversationId \}/, compose)
    assert_match(/\.onDisappear \{\s*if desk\.composing == agent\.conversationId \{ desk\.composing = nil \}/m, compose)
  end
end
