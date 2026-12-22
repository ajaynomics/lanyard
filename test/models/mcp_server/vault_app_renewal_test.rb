require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/passbolt_test_helper"
require_relative "../../test_helpers/fake_oauth_mcp"

# Slack's app lives in the workspace's vault, but the token a sign-in earns
# rotates on every renewal, so it is kept on the connector, encrypted, and
# renewed by one call at a time (McpServer::Renewal): two calls that find it
# expired at once send one refresh. Slack turns away a refresh token used
# twice, so a second refresh would cost the sign-in.
class McpServer::VaultAppRenewalTest < ActiveSupport::TestCase
  include AgentTestHelper
  include PassboltTestHelper

  # Fixture transactions would share one connection between the two calls,
  # and hold the very lock this test is about.
  self.use_transactional_tests = false

  SLACK = %r{\Ahttps://mcp\.slack\.com/}
  # Slack's metadata names its token address on slack.com, the host the vault entry is saved for.
  TOKEN = "https://slack.com/api/oauth.v2.user.access".freeze
  ELSEWHERE = "https://evil.example.test/token".freeze
  REFUSED = "slack's sign-in server named a token address its vault entry isn't for (evil.example.test, not slack.com), so nothing was sent.".freeze
  KEY = PassboltTestHelper::PRIVATE_KEY.sub("synthetic", "household").freeze
  PASS = "household-made-up-passphrase".freeze
  CLIENT_ID = "4410.7731".freeze

  setup do
    install_fake_passbolt(name: "Household Slack app", uri: "https://slack.com", username: CLIENT_ID)
    install_fake_native_vault
    @user = create_user(name: "Vault Renewal", email: "vault-renewal@example.test")
    @workspace = @user.personal_workspace
    @workspace.update!(passbolt_url: "https://vault.example.test", passbolt_private_key: KEY, passbolt_passphrase: PASS)
    @fake = FakeOauthMcp.new(token_endpoint: TOKEN)
    @fake.know_client(CLIENT_ID)
    @refresh_started, @release_refresh = Queue.new, Queue.new
    @hold_refresh = false
    # Hold the first refresh at Slack until the second call has arrived.
    slack = ->(env) do
      if @hold_refresh && env["PATH_INFO"] == URI(TOKEN).path && @signed_in
        @hold_refresh = false
        @refresh_started << true
        raise "timed out waiting to release refresh" unless @release_refresh.pop(timeout: 5)
      end
      @fake.call(env)
    end
    [ SLACK, %r{\Ahttps://slack\.com/}, %r{\Ahttps://evil\.example\.test/} ].each { stub_request(:any, it).to_rack(slack) }

    @connector = @user.mcp_servers.create!(name: "slack", **McpServer.gallery_attributes(:slack), vault_entry: "Household Slack app")
    @connector.finish_sign_in(Rack::Utils.parse_query(URI(Rack::MockRequest.new(@fake).get(@connector.sign_in_url).location).query))
    @signed_in = true
    @connector.update!(oauth_tokens: @connector.oauth_tokens.merge("expires_at" => 1.minute.ago.to_i))
    @expired = @connector.oauth_tokens
    @fake.token_requests.clear
    File.write(@passbolt_calls, "")
  end

  teardown do
    @release_refresh << true if @release_refresh
    remove_fake_passbolt
    @workspace&.mcp_servers&.destroy_all
    @user&.made_agents&.destroy_all
    @workspace&.destroy!
    @user&.destroy!
  end

  test "two calls that find the token expired send one refresh; the other uses its token or is told to try again; kept encrypted and never in the vault" do
    @hold_refresh = true
    first = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        server = McpServer.find(@connector.id) # tenancy-ok: the test's own connector, read afresh as a second request would
        server.call_tool("echo", { text: "hi" })
        server.oauth_tokens["access_token"]
      end
    end
    begin
      assert @refresh_started.pop(timeout: 5), "first call entered refresh"

      problem = assert_raises(McpServer::Renewing) do
        McpServer.find(@connector.id).call_tool("echo", { text: "hi" }) # tenancy-ok: the test's own connector, read afresh as a second request would
      end
      assert_equal "slack's sign-in is being renewed; try again in a few seconds.", problem.message
    ensure
      @release_refresh << true
    end
    renewed_token = first.value

    assert_equal 1, @fake.token_requests.count { it["grant_type"] == "refresh_token" }, "one refresh, not one per call"
    renewed = @connector.reload.oauth_tokens
    assert_not_equal @expired["access_token"], renewed["access_token"]
    assert_equal renewed["access_token"], renewed_token

    stored = McpServer.connection.select_value("SELECT oauth_tokens FROM mcp_servers WHERE id = #{@connector.id}")
    assert_equal %w[ h p ], JSON.parse(stored).keys.sort, "kept as ciphertext"
    [ renewed["access_token"], renewed["refresh_token"] ].each { assert_not_includes stored, it }

    assert_operator @native_reads.size, :>=, 1, "the app is read from the vault for the refresh"
    assert_empty passbolt_calls, "nothing is saved to the vault: passbolt-save never runs"
  ensure
    @release_refresh&.push(true)
    first&.join(5)
  end

  test "a renewal whose server now names a token address off the vault entry's host is refused by name, sends nothing there and lets the claim go" do
    @fake.token_endpoint = ELSEWHERE

    problem = assert_raises(McpServer::Unreachable) { @connector.call_tool("echo", { text: "hi" }) }
    assert_not_requested :any, ELSEWHERE
    assert_empty @fake.token_requests
    assert_equal REFUSED, problem.message
    assert_nil @connector.reload.refresh_claim, "the token never left, so the next renewal may send it"
  end

  test "the refresh after Slack turns a token away is refused by name too, and sends nothing there" do
    @connector.update!(oauth_tokens: @expired.merge("expires_at" => 1.hour.from_now.to_i))
    @fake.expire!
    @fake.token_endpoint = ELSEWHERE

    problem = assert_raises(McpServer::Unreachable) { @connector.call_tool("echo", { text: "hi" }) }
    assert_not_requested :any, ELSEWHERE
    assert_empty @fake.token_requests
    assert_equal REFUSED, problem.message
    assert_nil @connector.reload.refresh_claim
  end
end
