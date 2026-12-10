require "test_helper"

# The username the sign-up card gives someone, from their email: its front,
# without what follows a plus, lowercased, with only what a username allows,
# then 2, 3 and on when that is taken or kept.
class User::EmailHandleTest < ActiveSupport::TestCase
  test "the front of the email, without a plus or dots, lowercased" do
    assert_equal "marcosmith", User::EmailHandle.new("Marco.Smith+x@example.com").username
  end

  test "taken goes on to 2, then 3" do
    User.create!(oidc_sub: "a", email: "marco@example.org", username: "marco")
    assert_equal "marco2", User::EmailHandle.new("marco@example.com").username

    User.create!(oidc_sub: "b", email: "marco@example.net", username: "marco2")
    assert_equal "marco3", User::EmailHandle.new("marco@example.com").username
  end

  test "a username kept for the app, or a page's name, goes on to 2" do
    assert_equal "admin2", User::EmailHandle.new("admin@example.com").username
    assert_equal "mobile2", User::EmailHandle.new("mobile@example.com").username
  end

  test "an email with nothing a username allows gives none" do
    assert_nil User::EmailHandle.new("+robin@example.com").username
    assert_nil User::EmailHandle.new("").username
  end
end
