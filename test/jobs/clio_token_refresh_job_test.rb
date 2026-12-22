require "test_helper"
require "fugit"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/passbolt_test_helper"

# Every Monday each Clio connector renews its sign-in and keeps the refresh
# token Clio rotates, so one left unused still signs in. One that cannot
# renew sends the alert list one fixed line, never a token or Clio's answer,
# and the rest still renew.
class ClioTokenRefreshJobTest < ActiveSupport::TestCase
  include AgentTestHelper
  include PassboltTestHelper
  include ActionMailer::TestHelper

  TOKEN_URL = "https://app.clio.com/oauth/token".freeze

  setup do
    install_fake_passbolt(name: "Clio app", uri: "https://app.clio.com")
    ActionMailer::Base.deliveries.clear
  end

  teardown { remove_fake_passbolt }

  test "each Clio connector renews and keeps the rotated refresh token, encrypted" do
    alice, bob = connector("Alice", "clio-refresh-1111"), connector("Bob", "clio-refresh-2222")
    renews("clio-refresh-1111", to: "clio-refresh-1112")
    renews("clio-refresh-2222", to: "clio-refresh-2223")

    with_setting(:alerts, :emails, [ "ops@example.com" ]) { perform_enqueued_jobs { ClioTokenRefreshJob.perform_now } }

    assert_equal "clio-refresh-1112", alice.reload.oauth_tokens["refresh_token"]
    assert_equal "clio-refresh-2223", bob.reload.oauth_tokens["refresh_token"]
    raw = McpServer.connection.select_value(McpServer.sanitize_sql([ "SELECT oauth_tokens FROM mcp_servers WHERE id = ?", alice.id ]))
    assert_no_match(/clio-refresh|clio-access/, raw, "the column holds ciphertext, not the token")
    assert_empty ActionMailer::Base.deliveries
  end

  test "a connector that cannot renew sends one fixed alert, and the others still renew" do
    failing, renewing = connector("Alice", "clio-refresh-1111"), connector("Bob", "clio-refresh-2222")
    stub_request(:post, TOKEN_URL).with(body: hash_including("refresh_token" => "clio-refresh-1111"))
      .to_return(status: 400, body: { error: "invalid_grant", error_description: "secret-detail-9031" }.to_json)
    renews("clio-refresh-2222", to: "clio-refresh-2223")

    report = assert_error_reported(RuntimeError) do
      with_setting(:alerts, :emails, [ "ops@example.com" ]) { perform_enqueued_jobs { ClioTokenRefreshJob.perform_now } }
    end

    assert report.handled
    assert_includes report.error.message, "Clio connector #{failing.id}"
    assert_equal failing.id, report.context[:mcp_server_id]
    assert_no_match(/clio-refresh|clio-access|invalid_grant|secret-detail|#{PASSWORD}/, report.inspect)
    assert_equal "clio-refresh-2223", renewing.reload.oauth_tokens["refresh_token"]
    alert = ActionMailer::Base.deliveries.sole
    assert_equal [ "ops@example.com" ], alert.to
    assert_equal "Clio sign-in renewal failed", alert.subject
    assert_equal "Clio sign-in renewal failed for connector #{failing.id}. Reconnect Clio.", alert.body.to_s.strip
    assert_no_match(/clio-refresh|clio-access|invalid_grant|secret-detail|#{PASSWORD}/, alert.to_s)
  end

  test "runs every Monday at 3am Toronto time" do
    schedule = YAML.load_file(Rails.root.join("config/recurring.yml"), aliases: true).dig("production", "clio_token_refresh")
    assert_equal "ClioTokenRefreshJob", schedule["class"]
    assert_equal "0 3 * * 1 America/Toronto", Fugit.parse(schedule["schedule"]).to_cron_s
  end

  private
    def connector(name, refresh_token)
      create_user(name: name).mcp_servers.create!(name: "clio", **McpServer.gallery_attributes(:clio), vault_entry: "Clio app",
        oauth_tokens: { "access_token" => "clio-access-#{name}", "refresh_token" => refresh_token, "expires_at" => 20.days.from_now.to_i })
    end

    def renews(refresh_token, to:)
      stub_request(:post, TOKEN_URL)
        .with(body: hash_including("grant_type" => "refresh_token", "refresh_token" => refresh_token, "client_id" => "maya", "client_secret" => PASSWORD))
        .to_return(status: 200, headers: { "Content-Type" => "application/json" },
          body: { access_token: "clio-access-new-#{to}", refresh_token: to, token_type: "bearer", expires_in: 2_592_000 }.to_json)
    end
end
