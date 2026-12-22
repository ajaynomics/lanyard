require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# Signing out of a Google connector, or removing it, ends its grant at Google
# when no other sign-in may share it: one grant per Google account and app can
# cover several connectors, so revoking would sign those out too. When in doubt,
# nothing is revoked and GrantKept is reported. The token here is erased either way.
class McpServer::GoogleRevocationTest < ActiveSupport::TestCase
  include AgentTestHelper, ActiveJob::TestHelper

  TOKEN = "https://oauth2.googleapis.com/token".freeze
  TOKENINFO = "https://oauth2.googleapis.com/tokeninfo".freeze
  REVOKE = "https://oauth2.googleapis.com/revoke".freeze

  setup do
    @user = create_user(email: "alice@example.test")
    @revoked = []
    stub_request(:post, REVOKE).to_return do |request|
      @revoked << URI.decode_www_form(request.body.to_s).to_h["token"]
      { status: 200, body: "" }
    end
  end

  test "signing out of her last Google connector revokes its grant at Google and erases it here" do
    gmail = connector("gmail", refresh: "refresh-gmail")

    perform_enqueued_jobs(only: GoogleGrantRevokeJob) { gmail.sign_out }

    assert_equal [ "refresh-gmail" ], @revoked
    assert_not gmail.reload.signed_in?
  end

  test "removing her last Google connector revokes its grant at Google" do
    calendar = connector("calendar", refresh: "refresh-calendar")

    perform_enqueued_jobs(only: GoogleGrantRevokeJob) { calendar.destroy! }

    assert_equal [ "refresh-calendar" ], @revoked
  end

  test "the queued job seals the sign-in instead of keeping refresh token or client secret in clear text" do
    gmail = connector("gmail", refresh: "refresh-gmail")

    assert_enqueued_jobs 1, only: GoogleGrantRevokeJob do
      gmail.sign_out
    end

    serialized = enqueued_jobs.last["arguments"].inspect
    assert_no_match "refresh-gmail", serialized
    assert_no_match "instance-secret", serialized
  end

  test "with another Google connector of hers still signed in, signing out or removing only erases here" do
    gmail = connector("gmail", refresh: "refresh-gmail")
    calendar = connector("calendar", refresh: "refresh-calendar")
    drive = connector("drive", refresh: "refresh-drive")

    log = capture_log do
      assert_no_error_reported do
        with_google_app do
          perform_enqueued_jobs(only: GoogleGrantRevokeJob) do
            gmail.sign_out
            calendar.destroy!
          end
        end
      end
    end

    assert_empty @revoked
    assert_not_requested :post, TOKEN
    assert_not_requested :post, TOKENINFO
    assert_not gmail.reload.signed_in?
    assert drive.reload.signed_in?
    assert_match "McpServer #{gmail.id}: Google grant kept (own_other)", log
    assert_match "McpServer #{calendar.id}: Google grant kept (own_other)", log
  end

  test "another person's connector on the same Google account keeps the grant" do
    gmail = connector("gmail", refresh: "refresh-alice")
    robin = create_user(name: "Robin", email: "robin@example.test")
    connector("calendar", refresh: "refresh-robin", user: robin)
    stub_tokeninfo("refresh-alice" => "sub-1", "refresh-robin" => "sub-1")

    log = capture_log do
      assert_no_error_reported do
        with_google_app { perform_enqueued_jobs(only: GoogleGrantRevokeJob) { gmail.destroy! } }
      end
    end

    assert_empty @revoked
    assert_match "McpServer #{gmail.id}: Google grant kept (shared_account)", log
  end

  test "another person's connector on a different Google account does not stop the revoke" do
    gmail = connector("gmail", refresh: "refresh-alice")
    robin = create_user(name: "Robin", email: "robin@example.test")
    connector("calendar", refresh: "refresh-robin", user: robin)
    stub_tokeninfo("refresh-alice" => "sub-1", "refresh-robin" => "sub-2")

    with_google_app { perform_enqueued_jobs(only: GoogleGrantRevokeJob) { gmail.destroy! } }

    assert_equal [ "refresh-alice" ], @revoked
  end

  test "checking another person's unexpired connector uses its stored access token without refreshing it" do
    gmail = connector("gmail", refresh: "refresh-alice")
    robin = create_user(name: "Robin", email: "robin@example.test")
    connector("calendar", refresh: "refresh-robin", user: robin, access: "access-robin-unexpired", expires_at: 1.hour.from_now.to_i)
    stub_tokeninfo("refresh-alice" => "sub-1", "robin-unexpired" => "sub-1")

    assert_no_error_reported do
      with_google_app { perform_enqueued_jobs(only: GoogleGrantRevokeJob) { gmail.destroy! } }
    end

    assert_empty @revoked
    assert_requested :post, TOKEN, times: 1
    assert_not_requested(:post, TOKEN) { it.body.include?("refresh-robin") }
    assert_requested(:post, TOKENINFO) { it.body.include?("access-robin-unexpired") }
  end

  test "checking another person's expired connector refreshes it" do
    gmail = connector("gmail", refresh: "refresh-alice")
    robin = create_user(name: "Robin", email: "robin@example.test")
    connector("calendar", refresh: "refresh-robin", user: robin, access: "access-expired", expires_at: 1.minute.ago.to_i)
    stub_tokeninfo("refresh-alice" => "sub-1", "refresh-robin" => "sub-2")

    with_google_app { perform_enqueued_jobs(only: GoogleGrantRevokeJob) { gmail.destroy! } }

    assert_equal [ "refresh-alice" ], @revoked
    assert_requested(:post, TOKEN) { it.body.include?("refresh-robin") }
  end

  test "when refreshing another person's expired connector fails, nothing is revoked and GrantKept is reported" do
    gmail = connector("gmail", refresh: "refresh-alice")
    robin = create_user(name: "Robin", email: "robin@example.test")
    connector("calendar", refresh: "refresh-robin", user: robin, access: "access-expired", expires_at: 1.minute.ago.to_i)
    stub_tokeninfo_only("refresh-alice" => "sub-1")
    stub_request(:post, TOKEN).to_return do |request|
      refresh = URI.decode_www_form(request.body.to_s).to_h["refresh_token"]
      if refresh == "refresh-robin"
        { status: 503, body: { error: "temporarily_unavailable" }.to_json }
      else
        { status: 200, body: { access_token: "fresh-#{refresh}", expires_in: 3600 }.to_json }
      end
    end

    report = assert_error_reported(GoogleGrantRevokeJob::GrantKept) do
      with_google_app { perform_enqueued_jobs(only: GoogleGrantRevokeJob) { gmail.destroy! } }
    end

    assert_empty @revoked
    assert_equal "DurableAssistants::Google::RefreshError", report.error.message
    assert_no_match(/refresh-|access-|instance-secret/, report.error.message)
    assert_no_match(/refresh-|access-|instance-secret/, report.context.inspect)
  end

  test "when Google cannot say whose account a sign-in is, nothing is revoked and the report names no token" do
    gmail = connector("gmail", refresh: "refresh-alice")
    robin = create_user(name: "Robin", email: "robin@example.test")
    connector("calendar", refresh: "refresh-robin", user: robin)
    stub_tokeninfo("refresh-alice" => "sub-1")

    report = assert_error_reported(GoogleGrantRevokeJob::GrantKept) do
      with_google_app { perform_enqueued_jobs(only: GoogleGrantRevokeJob) { gmail.destroy! } }
    end

    assert_empty @revoked
    assert_equal "DurableAssistants::Google::Error", report.error.message
    assert_equal gmail.id, report.context[:mcp_server_id]
    assert_equal @user.id, report.context[:user_id]
    assert_no_match(/refresh-|access-|instance-secret/, report.error.message)
    assert_no_match(/refresh-|access-|instance-secret/, report.context.inspect)
  end

  test "a signed-out Google sibling does not keep the last signed-in Google connector from revoking" do
    gmail = connector("gmail", refresh: "refresh-gmail")
    with_google_app { @user.mcp_servers.create!(name: "calendar", **McpServer.gallery_attributes("calendar")) }

    perform_enqueued_jobs(only: GoogleGrantRevokeJob) { gmail.sign_out }

    assert_equal [ "refresh-gmail" ], @revoked
    assert_not gmail.reload.signed_in?
  end

  test "a rolled-back sign-out does not revoke at Google on a later save" do
    gmail = connector("gmail", refresh: "refresh-gmail")

    McpServer.transaction do
      gmail.sign_out
      raise ActiveRecord::Rollback
    end
    perform_enqueued_jobs(only: GoogleGrantRevokeJob) { gmail.reload.update!(name: "gmail_renamed") }

    assert_empty @revoked
    assert_not_requested :post, REVOKE
    assert gmail.reload.signed_in?
  end

  test "a refusal from Google still erases the sign-in here, and the report names no token" do
    stub_request(:post, REVOKE).to_return(status: 503)
    gmail = connector("gmail", refresh: "refresh-gmail")

    report = assert_error_reported(GoogleGrantRevokeJob::GrantKept) do
      perform_enqueued_jobs(only: GoogleGrantRevokeJob) { gmail.sign_out }
    end

    assert_not gmail.reload.signed_in?
    assert_equal "DurableAssistants::Google::Error", report.error.message
    assert_equal gmail.id, report.context[:mcp_server_id]
    assert_equal @user.id, report.context[:user_id]
    assert_no_match(/refresh-gmail|access-gmail|instance-secret/, report.error.message)
    assert_no_match(/refresh-gmail|access-gmail|instance-secret/, report.context.inspect)
  end

  test "a network timeout from Google still leaves the connector removed, and reports without leaking tokens" do
    stub_request(:post, REVOKE).to_raise(Net::ReadTimeout)
    gmail = connector("gmail", refresh: "refresh-gmail")

    report = assert_error_reported(GoogleGrantRevokeJob::GrantKept) do
      perform_enqueued_jobs(only: GoogleGrantRevokeJob) { gmail.destroy! }
    end

    assert_not McpServer.exists?(gmail.id) # tenancy-ok: proving the destroyed connector is gone
    assert_equal "DurableAssistants::Google::Error", report.error.message
    assert_equal gmail.id, report.context[:mcp_server_id]
    assert_equal @user.id, report.context[:user_id]
    assert_no_match(/refresh-gmail|access-gmail|instance-secret/, report.error.message)
    assert_no_match(/refresh-gmail|access-gmail|instance-secret/, report.context.inspect)
  end

  # An app that can't be read made the removed sign-in's app
  # unknown, which no other sign-in matched, so the grant was revoked without asking whose account each was.
  test "when the removed sign-in's app couldn't be read, another person's signed-in connector keeps the grant, and GrantKept says so" do
    gmail = connector("gmail", refresh: "refresh-alice")
    robin = create_user(name: "Robin", email: "robin@example.test")
    connector("calendar", refresh: "refresh-robin", user: robin)
    stub_tokeninfo("refresh-alice" => "sub-1", "refresh-robin" => "sub-2")
    sealed = GoogleGrantRevokeJob.seal(gmail)

    report = assert_error_reported(GoogleGrantRevokeJob::GrantKept) do
      with_google_app { GoogleGrantRevokeJob.perform_now(sealed) }
    end

    assert_empty @revoked
    assert_not_requested :post, TOKEN
    assert_equal "unknown_app", report.error.message
    assert_equal gmail.id, report.context[:mcp_server_id]
  end

  test "when another person's signed-in connector's app can't be read, the grant is kept, and GrantKept says so" do
    gmail = connector("gmail", refresh: "refresh-alice")
    robin = create_user(name: "Robin", email: "robin@example.test")
    connector("calendar", refresh: "refresh-robin", user: robin)
    stub_tokeninfo("refresh-alice" => "sub-1", "refresh-robin" => "sub-2")
    sealed = with_google_app { GoogleGrantRevokeJob.seal(gmail) }

    report = assert_error_reported(GoogleGrantRevokeJob::GrantKept) do
      GoogleGrantRevokeJob.perform_now(sealed)
    end

    assert_empty @revoked
    assert_not_requested :post, TOKEN
    assert_equal "unknown_app", report.error.message
  end

  # One of her own other sign-ins kept the grant with only a log line, though an app that can't be read
  # can't say it is the same app. Kept, and said: GrantKept, as for another person's.
  test "when the removed sign-in's app couldn't be read, her own other connector keeps the grant, and GrantKept says so" do
    gmail = connector("gmail", refresh: "refresh-gmail")
    connector("calendar", refresh: "refresh-calendar")
    sealed = GoogleGrantRevokeJob.seal(gmail)

    report = assert_error_reported(GoogleGrantRevokeJob::GrantKept) do
      with_google_app { GoogleGrantRevokeJob.perform_now(sealed) }
    end

    assert_empty @revoked
    assert_equal "unknown_app", report.error.message
  end

  test "when her own other connector's app can't be read, the grant is kept, and GrantKept says so" do
    gmail = connector("gmail", refresh: "refresh-gmail")
    connector("calendar", refresh: "refresh-calendar")
    sealed = with_google_app { GoogleGrantRevokeJob.seal(gmail) }

    report = assert_error_reported(GoogleGrantRevokeJob::GrantKept) do
      GoogleGrantRevokeJob.perform_now(sealed)
    end

    assert_empty @revoked
    assert_equal "unknown_app", report.error.message
  end

  test "when no app can be read at all, her own other connector keeps the grant, and GrantKept says so" do
    gmail = connector("gmail", refresh: "refresh-gmail")
    connector("calendar", refresh: "refresh-calendar")

    report = assert_error_reported(GoogleGrantRevokeJob::GrantKept) do
      perform_enqueued_jobs(only: GoogleGrantRevokeJob) { gmail.destroy! }
    end

    assert_empty @revoked
    assert_equal "unknown_app", report.error.message
  end

  test "her last Google connector on an app that can be read still revokes, reporting nothing" do
    gmail = connector("gmail", refresh: "refresh-gmail")

    assert_no_error_reported do
      with_google_app { perform_enqueued_jobs(only: GoogleGrantRevokeJob) { gmail.destroy! } }
    end

    assert_equal [ "refresh-gmail" ], @revoked
  end

  test "client_of rescues McpServer::Unreachable and revoke still runs when Google's instance app is unset" do
    gmail = connector("gmail", refresh: "refresh-gmail")
    assert_not McpServer.instance_app?(:google)
    assert_equal({}, GoogleGrantRevokeJob.client_of(gmail))

    GoogleGrantRevokeJob.perform_now(GoogleGrantRevokeJob.seal(gmail))

    assert_equal [ "refresh-gmail" ], @revoked
  end

  private
    def connector(kind, refresh:, user: @user, access: "access-#{refresh}", expires_at: 1.hour.from_now.to_i)
      with_google_app do
        user.mcp_servers.create!(name: kind, **McpServer.gallery_attributes(kind), refreshed_at: Time.current,
          oauth_tokens: { "access_token" => access, "refresh_token" => refresh, "expires_at" => expires_at })
      end
    end

    def stub_tokeninfo(subjects)
      stub_request(:post, TOKEN).to_return do |request|
        refresh = URI.decode_www_form(request.body.to_s).to_h["refresh_token"]
        { status: 200, body: { access_token: "fresh-#{refresh}", expires_in: 3600 }.to_json }
      end
      stub_tokeninfo_only(subjects)
    end

    def stub_tokeninfo_only(subjects)
      stub_request(:post, TOKENINFO).to_return do |request|
        token = URI.decode_www_form(request.body.to_s).to_h["access_token"]
        key = token.delete_prefix("fresh-").delete_prefix("access-")
        if (sub = subjects[key])
          { status: 200, body: { sub: sub }.to_json }
        else
          { status: 500, body: { error: "invalid_request" }.to_json }
        end
      end
    end

    def with_google_app
      x = Rails.application.config.x
      saved, x.connectors = x.connectors, x.connectors.to_h.deep_merge(apps: { google: { client_id: "instance-id", client_secret: "instance-secret" } })
      yield
    ensure
      x.connectors = saved
    end

    def capture_log
      output = StringIO.new
      logger = ActiveSupport::Logger.new(output)
      Rails.logger.broadcast_to(logger)
      yield
      output.string
    ensure
      Rails.logger.stop_broadcasting_to(logger)
    end
end
