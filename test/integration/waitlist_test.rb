require "test_helper"

# An access list (ACCESS__EMAILS) keeps whom it turns away on a waitlist that admins read.
class WaitlistTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper, ActiveJob::TestHelper
  WAITLISTED = "You’re on the waitlist. We’ll email you when you’re in.".freeze

  teardown { OmniAuth.config.mock_auth[:ajent] = nil }

  test "a verified email the list turns away is kept once and told it is on the waitlist" do
    with_setting(:access, :emails, %w[ sam@example.com ]) do
      2.times do
        sign_in_via_ajent(subject: "sub-stranger", email: "Stranger@Example.net", ordinary: false)

        assert_equal sign_in_path, path
        assert_equal WAITLISTED, flash[:alert]
        assert_includes response.body, ERB::Util.html_escape(WAITLISTED)
      end

      assert_equal [ "stranger@example.net" ], WaitlistEntry.pluck(:email)
      assert_no_enqueued_emails
      assert_nil User.find_by(oidc_sub: "sub-stranger")
    end
  end

  test "a waitlisted person sees only the waitlist, not the door's welcome or its sign-in button" do
    with_setting(:access, :emails, %w[ sam@example.com ]) do
      with_setting(:app, :paperwork_look, true) do
        with_setting(:app, :sign_up_card, true) do
          sign_in_via_ajent(subject: "sub-stranger", email: "stranger@example.net", ordinary: false)

          assert_equal sign_in_path, path
          assert_select "section.sign-in--door" do
            assert_select "h1", "You’re on the waitlist."
            assert_select "p", "We’ll email you when you’re in."
            assert_select "h1", text: "Your assistant is at her desk.", count: 0
            assert_select "button, a", text: /Continue with|Hire yours/, count: 0
          end
        end
      end
    end
  end

  # Still signed in at the provider: Check again asks it once more, and Sign out ends that sign-in, coming back here.
  test "a waitlisted person can check whether they are in yet, or sign out to use another account" do
    with_setting(:access, :emails, %w[ sam@example.com ]) do
      sign_in_via_ajent(subject: "sub-stranger", email: "stranger@example.net", ordinary: false)

      assert_select "section.sign-in--door" do
        assert_select "form[action=?][method=post] button", ajent_auth_path, text: "Check again"
        sign_out = css_select("a").find { it.text == "Sign out" }
        assert sign_out, "a Sign out link"
        logout = URI(sign_out["href"])
        assert_equal "#{Rails.application.config.x.oidc.issuer}/oauth/logout", "#{logout.scheme}://#{logout.host}#{logout.path}"
        assert_equal({ "client_id" => Rails.application.config.x.oidc.client_id, "post_logout_redirect_uri" => root_url },
          Rack::Utils.parse_query(logout.query))
      end
    end
  end

  test "a waitlisted email an admin let in signs in; one still waiting is refused" do
    WaitlistEntry.create!(email: "let-in@example.net", admitted_at: Time.current)
    WaitlistEntry.create!(email: "waiting@example.net")
    with_setting(:access, :emails, %w[ sam@example.com ]) do
      sign_in_via_ajent(subject: "sub-waiting", email: "waiting@example.net", ordinary: false)
      assert_equal WAITLISTED, flash[:alert]

      sign_in_via_ajent(subject: "sub-let-in", email: "let-in@example.net", ordinary: false)
      assert_not_equal sign_in_path, path
      assert User.find_by(oidc_sub: "sub-let-in")
    end
  end

  test "an unconfirmed email is not kept" do
    with_setting(:access, :emails, %w[ sam@example.com ]) do
      sign_in_via_ajent(subject: "sub-stranger", email: "stranger@example.net", email_verified: false, ordinary: false)

      assert_equal SessionsController::UNCONFIRMED, flash[:alert]
      assert_equal 0, WaitlistEntry.count
    end
  end

  test "a listed email signs in and is not kept" do
    with_setting(:access, :emails, %w[ sam@example.com ]) do
      sign_in_via_ajent(subject: "sub-sam", email: "sam@example.com", ordinary: false)

      assert_not_equal sign_in_path, path
      assert_equal 0, WaitlistEntry.count
    end
  end

  test "an install that serves one person keeps no waitlist, even with a list, nor a blank or overlong email or no subject" do
    with_setting(:access, :emails, %w[ sam@example.com ]) do
      with_setting(:access, :owner, "sam@example.com") do
        sign_in_via_ajent(subject: "sub-stranger", email: "stranger@example.net", ordinary: false)
        assert_equal SessionsController::NOT_ADMITTED, flash[:alert]
      end
      [ [ "sub-odd", "" ], [ "sub-odd", "#{"a" * 250}@example.net" ], [ "", "stranger@example.net" ] ].each do |subject, email|
        sign_in_via_ajent(subject:, email:, ordinary: false)
        assert_equal SessionsController::NOT_ADMITTED, flash[:alert]
      end
      assert_equal 0, WaitlistEntry.count
    end
  end

  test "an admin reads the waitlist, newest first, with Let in for those still waiting" do
    older = WaitlistEntry.create!(email: "older@example.net", created_at: 2.days.ago)
    newer = WaitlistEntry.create!(email: "newer@example.net", admitted_at: Time.current)

    sign_in_via_ajent
    with_setting(:access, :admins, %w[ operator@example.com ]) do
      get admin_waitlist_path
      assert_response :success
      rows = css_select("#admin_waitlist li").map(&:text)
      assert_equal 2, rows.size
      assert_match "newer@example.net", rows.first
      assert_match "older@example.net", rows.last
      assert_select "form[action=?] button", admin_waitlist_entry_admission_path(older), text: "Let in"
      assert_select "form[action=?]", admin_waitlist_entry_admission_path(newer), count: 0
    end
  end

  test "an admin lets someone in once: they're admitted and emailed once, through the test mailer only" do
    entry = WaitlistEntry.create!(email: "waiting@example.net")
    sign_in_via_ajent
    with_setting(:access, :admins, %w[ operator@example.com ]) do
      with_setting(:mail, :smtp_address, "smtp.example.test") do
        assert_equal :test, ActionMailer::Base.delivery_method
        perform_enqueued_jobs do
          2.times { post admin_waitlist_entry_admission_path(entry) }
        end
        assert_redirected_to admin_waitlist_path
      end
    end

    assert entry.reload.admitted_at
    assert_equal [ [ "waiting@example.net" ] ], ActionMailer::Base.deliveries.map(&:to)
  end

  test "with no mail server, letting someone in sends nothing" do
    entry = WaitlistEntry.create!(email: "waiting@example.net")
    sign_in_via_ajent
    with_setting(:access, :admins, %w[ operator@example.com ]) do
      with_setting(:mail, :smtp_address, nil) do
        assert_no_enqueued_emails { post admin_waitlist_entry_admission_path(entry) }
      end
    end
    assert entry.reload.admitted_at
  end

  test "nobody but an admin can let someone in" do
    entry = WaitlistEntry.create!(email: "waiting@example.net")
    sign_in_via_ajent(subject: "member", email: "member@example.com")

    assert_no_enqueued_emails { post admin_waitlist_entry_admission_path(entry) }
    assert_response :not_found
    assert_nil entry.reload.admitted_at
  end

  test "signed out, the waitlist sends you to sign in" do
    get admin_waitlist_path
    assert_redirected_to sign_in_path
  end

  test "to anyone else the waitlist does not exist" do
    WaitlistEntry.create!(email: "stranger@example.net")
    sign_in_via_ajent(subject: "member", email: "member@example.com")

    get admin_waitlist_path
    assert_response :not_found
    assert_no_match "stranger@example.net", response.body
  end
end
