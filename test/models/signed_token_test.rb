require "test_helper"

# The short token links share (SignedToken): its id for its purpose while it lasts, and, read lapsed, still whose.
class SignedTokenTest < ActiveSupport::TestCase
  test "a token names its id for its purpose while it lasts, and nothing for another purpose, changed or later" do
    token = SignedToken.generate("connect_gmail_for_1", 42, expires_in: 1.hour)
    assert_equal 42, SignedToken.verify(token, "connect_gmail_for_1")
    assert_nil SignedToken.verify(token, "connect_gmail_for_2")
    assert_nil SignedToken.verify(token.sub(/\A\w+/, "43"), "connect_gmail_for_1")
    assert_nil SignedToken.verify(token.sub(/.\z/) { it == "a" ? "b" : "a" }, "connect_gmail_for_1")
    travel 1.hour + 1.second
    assert_nil SignedToken.verify(token, "connect_gmail_for_1")
  end

  test "read lapsed, a token still says its id and when it lapsed; changed, nothing" do
    freeze_time
    token = SignedToken.generate("connect_google", 7, expires_in: 1.hour)
    lapses = 1.hour.from_now.to_i
    travel 2.hours
    assert_equal [ 7, Time.at(lapses) ], SignedToken.read(token, "connect_google")
    assert_nil SignedToken.read("#{token}x", "connect_google")
  end

  # A signature cut short is a prefix of the true one, so it must be refused by its length, not by comparing it.
  test "a token whose signature is cut short names nothing" do
    token = SignedToken.generate("connect_gmail", 42, expires_in: 1.hour)
    assert_nil SignedToken.read(token.delete_suffix(token.last), "connect_gmail"), "21 characters"
    assert_nil SignedToken.read(token.sub(/-[^-]+\z/) { it.first(2) }, "connect_gmail"), "1 character"
    assert_nil SignedToken.verify(token.sub(/-[^-]+\z/) { it.first(2) }, "connect_gmail")
  end

  # Screen links sent just before tokens were cut to 22 characters carry all 43 of the same HMAC.
  test "a token with the whole signature, as screen links were made, still names its id" do
    token = SignedToken.generate("screen_for_1", 9, expires_in: 10.minutes)
    id, expiry = token.split("-")
    whole = "#{id}-#{expiry}-#{SignedToken.send(:signature, "screen_for_1", id, expiry)}"
    assert_equal 43, whole.split("-").last.length
    assert_equal 9, SignedToken.verify(whole, "screen_for_1")
  end
end
