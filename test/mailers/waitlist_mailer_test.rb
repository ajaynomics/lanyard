require "test_helper"

# "You’re in": to an email an admin let in from the waitlist, the sign-in link,
# and the account rep where the install names one, as the welcome email does.
class WaitlistMailerTest < ActionMailer::TestCase
  test "says which account is in and points to sign-in, not to this email address, sending nothing" do
    entry = WaitlistEntry.create!(email: "let-in@example.net", admitted_at: Time.current)

    assert_no_emails do
      body = WaitlistMailer.admitted(entry).body.to_s
      assert_equal "You’re in: we let in let-in@example.net. Sign in to get started:", body.lines.first.chomp
      assert_no_match(/with this email address/, body)
    end
  end

  test "says they're in, links sign-in, and names the account rep" do
    entry = WaitlistEntry.create!(email: "let-in@example.net", admitted_at: Time.current)

    with_setting(:app, :account_rep_name, "Robin") do
      with_setting(:app, :support_address, "rep@example.test") do
        mail = WaitlistMailer.admitted(entry)

        assert_equal [ "let-in@example.net" ], mail.to
        assert_equal "You’re in", mail.subject
        body = mail.body.to_s
        assert_includes body, "/sign_in"
        assert_includes body, "Robin, your account rep, will check in as needed. Reach Robin anytime at rep@example.test."
      end
    end
  end

  test "tells one admin who is waiting and links the waitlist, sending nothing" do
    entry = WaitlistEntry.create!(email: "waiting@example.net")

    assert_no_emails do
      mail = WaitlistMailer.joined(entry, "first-admin@example.test")
      assert_equal [ "first-admin@example.test" ], mail.to
      assert_equal "On the waitlist: waiting@example.net", mail.subject
      body = mail.body.to_s
      assert_equal "waiting@example.net asked to sign in and is on the waitlist. Let them in or leave them waiting:", body.lines.first.chomp
      assert_includes body, "/admin/waitlist"
    end
  end

  test "names no rep where the install has none" do
    entry = WaitlistEntry.create!(email: "let-in@example.net", admitted_at: Time.current)

    with_setting(:app, :account_rep_name, nil) do
      assert_no_match(/account rep/, WaitlistMailer.admitted(entry).body.to_s)
    end
  end
end
