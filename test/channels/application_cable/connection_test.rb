require "test_helper"

# Rails' connection test cookie jar stands in for the browser's signed cookie
# naming its sign-in (Session), so these prove the rule (who is let in), not
# the cookie's signature; the browser tests, whose pages open real
# connections, prove the cookie.
class ApplicationCable::ConnectionTest < ActionCable::Connection::TestCase
  KEY = Rails.application.config.session_options[:key]

  setup { @user = User.sign_in!(sub: "sub-1", email: "operator@example.com", name: "Operator") }

  test "a signed-in, admitted person connects" do
    cookies.signed[:session_id] = @user.sessions.create!(email: @user.email).id
    connect

    assert_equal @user, connection.current_user
  end

  test "someone signed in as the install's owner is let in by their own email, not the owner's" do
    cookies.signed[:session_id] = @user.sessions.create!(email: "member@example.com").id
    connect
    assert_equal @user, connection.current_user
  end

  test "a sign-in ended by signing out connects nobody" do
    session = @user.sessions.create!(email: @user.email)
    session.destroy
    cookies.signed[:session_id] = session.id

    assert_reject_connection { connect }
  end

  test "a session cookie that names the person but no session of theirs, as one from before sign-out, connects nobody" do
    cookies.encrypted[KEY] = { value: { "user_id" => @user.id, "email" => @user.email } }
    assert_reject_connection { connect }
  end

  test "no session, and every identity header there is, connect nobody" do
    forged = { "Cf-Access-Authenticated-User-Email" => "operator@example.com", "X-Forwarded-User" => "operator@example.com",
               "X-Forwarded-Email" => "operator@example.com", "Remote-User" => "operator@example.com", "X-Forwarded-For" => "127.0.0.1" }

    assert_reject_connection { connect headers: forged }
    cookies[KEY] = "forged"
    assert_reject_connection { connect headers: forged }
  end
end
