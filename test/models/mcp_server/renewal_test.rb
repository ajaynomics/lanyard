require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/fake_oauth_mcp"

# A connector whose refresh token works once (rotating_refresh, Slack's) is
# renewed without holding a write lock while the service answers: it claims
# the refresh token in a short transaction, asks with none open, and saves
# only if the row still holds the token it claimed. The token endpoint can
# stall or refuse through WebMock to_rack, and is marked as rotating like a
# gallery entry.
class McpServer::RenewalTest < ActiveSupport::TestCase
  include AgentTestHelper

  # Fixture transactions would share one connection between the threads,
  # and hold a write lock of their own.
  self.use_transactional_tests = false

  ORIGIN = "https://rotating.example.test".freeze
  URL = "#{ORIGIN}/mcp".freeze

  setup do
    @fake = FakeOauthMcp.new
    @mutex = Mutex.new
    @stall, @refusal, @token_hit, @bearers, @answer = 0, nil, Queue.new, [], Queue.new
    stub_request(:any, %r{\A#{Regexp.escape(ORIGIN)}/}).to_rack(->(env) {
      if env["PATH_INFO"] == "/token" && (@stall.positive? || @refusal)
        @token_hit << true
        released = @answer.pop(timeout: @stall)
        next @refusal if @refusal
        raise "test did not release the stalled token response" unless released
      end
      @mutex.synchronize do
        @bearers << env["HTTP_AUTHORIZATION"] if env["PATH_INFO"] == "/mcp"
        @fake.call(env)
      end
    })
    x = Rails.application.config.x
    @connectors, x.connectors = x.connectors, x.connectors.to_h.deep_merge(
      gallery: { rotating: { label: "Rotating", url: URL, rotating_refresh: true } })
    @user = create_user(name: "Connector Renewal", email: "renewal@example.test")
    @workspace = @user.personal_workspace
    @connector = sign_in(@user.mcp_servers.create!(name: "fake", url: URL))
    @connector.update!(oauth_tokens: @connector.oauth_tokens.merge("expires_at" => 1.minute.ago.to_i))
    @expired = "Bearer #{@connector.oauth_tokens["access_token"]}"
    @fake.token_requests.clear
  end

  teardown do
    @answer&.close
    Rails.application.config.x.connectors = @connectors if @connectors
    @workspace&.mcp_servers&.destroy_all
    @user&.made_agents&.destroy_all
    @workspace&.destroy!
    @user&.destroy!
  end

  test "only Slack's gallery entries are marked rotating; the rest renew as the gem does" do
    gallery = Rails.application.config_for(:connectors)[:gallery]
    assert_equal %i[ slack slack_web ], gallery.select { |_, entry| entry[:rotating_refresh] }.keys
    assert McpServer.new(**McpServer.gallery_attributes(:slack)).rotating_refresh?
    assert_not McpServer.new(**McpServer.gallery_attributes(:github)).rotating_refresh?
    assert_not McpServer.new(**McpServer.gallery_attributes(:gmail)).rotating_refresh?
    assert @connector.rotating_refresh?
  end

  # The service answers once the write is done, or after most of the renewal's
  # own TIMEOUT: a write that waited on the renewal takes about that long, and a
  # loaded CI host still has seconds to spare for one that did not.
  test "a write elsewhere in the app goes through at once while the service is slow to renew" do
    @stall = McpServer::Renewal::TIMEOUT - 2
    renewing = in_thread { call_tool }
    @token_hit.pop

    took = seconds { User.where(id: @user.id).update_all(updated_at: Time.current) } # tenancy-ok: the test's own user, as any request would write it
    @answer << true
    assert_operator took, :<, 5, "the write waited on the renewal"
    assert_equal "echo: hi", renewing.value.dig("content", 0, "text")
  end

  test "of two calls that find the token expired, one renews and the other is told to try again, sending nothing with the expired token" do
    @stall = McpServer::Renewal::TIMEOUT - 2
    renewing = in_thread { call_tool }
    @token_hit.pop

    error = assert_raises(McpServer::Renewing) { call_tool }
    @answer << true
    assert_equal "fake's sign-in is being renewed; try again in a few seconds.", error.message
    assert_equal "echo: hi", renewing.value.dig("content", 0, "text")
    assert_equal 1, @fake.token_requests.count { it["grant_type"] == "refresh_token" }, "one refresh, not one per call"
    assert_not_includes @bearers, @expired
  end

  test "an answer that comes back after newer tokens were saved does not overwrite them" do
    newer = sign_in(@user.mcp_servers.create!(name: "other", url: URL)).oauth_tokens
    @stall = McpServer::Renewal::TIMEOUT - 2
    renewing = in_thread { call_tool }
    @token_hit.pop

    took = seconds { McpServer.find(@connector.id).update!(oauth_tokens: newer) } # tenancy-ok: the test's own connector, as a new sign-in saves it
    @answer << true
    assert_operator took, :<, 5, "the save waited on the renewal"
    assert_equal "echo: hi", renewing.value.dig("content", 0, "text")
    assert_equal newer.slice("access_token", "refresh_token"), @connector.reload.oauth_tokens.slice("access_token", "refresh_token")
  end

  test "a renewal the service turns away is never tried again, even after two minutes: the person signs in again" do
    @refusal = [ 503, {}, [] ]
    error = nil
    report = assert_error_reported(RuntimeError) { error = assert_raises(McpServer::SignInNeeded) { call_tool } }
    assert report.handled
    assert_equal @connector.id, report.context[:mcp_server_id]
    assert_not_includes report.inspect, @connector.oauth_tokens["refresh_token"]
    assert_not_includes report.inspect, @connector.oauth_tokens["access_token"]
    assert_equal "fake needs you to sign in again.", error.message
    assert @connector.reload.sign_in_needed?

    @refusal = nil
    travel McpServer::Renewal::CLAIM_LASTS + 1.second do
      assert_raises(McpServer::SignInNeeded) { call_tool }
    end
    assert_equal 1, @token_hit.size, "the refresh token was sent once"
    assert_not_includes @bearers, @expired
  end

  test "a 401 from the server while another call renews sends no second refresh" do
    expiring_soon
    @stall = McpServer::Renewal::TIMEOUT - 2
    renewing = in_thread { call_tool }
    @token_hit.pop
    @mutex.synchronize { @fake.expire! }

    error = assert_raises(McpServer::Renewing) { call_tool }
    @answer << true
    assert_equal "fake's sign-in is being renewed; try again in a few seconds.", error.message
    assert_equal "echo: hi", renewing.value.dig("content", 0, "text")
    assert_empty @token_hit, "no second refresh"
    assert_equal 1, @fake.token_requests.count { it["grant_type"] == "refresh_token" }
  end

  test "a refresh with no answer in time is never sent again; once the access token expires, sign in again" do
    faraday = Faraday.new { McpServer::Renewal.new(@connector).send(:watch, it) }
    assert_equal McpServer::Renewal::TIMEOUT, faraday.options.open_timeout
    assert_equal McpServer::Renewal::TIMEOUT, faraday.options.timeout

    expiring_soon
    timed_out = stub_request(:post, "#{ORIGIN}/token").to_return do
      @token_hit << true
      raise Net::ReadTimeout
    end
    report = assert_error_reported(RuntimeError) do
      assert_equal "echo: hi", call_tool.dig("content", 0, "text"), "the access token still works"
    end
    assert report.handled
    assert_equal @connector.id, report.context[:mcp_server_id]
    assert_equal "echo: hi", call_tool.dig("content", 0, "text")
    sent = @bearers.size

    travel McpServer::Renewal::CLAIM_LASTS + 1.minute do
      error = assert_raises(McpServer::SignInNeeded) { call_tool }
      assert_equal "fake needs you to sign in again.", error.message
      assert_raises(McpServer::SignInNeeded) { call_tool }
    end
    assert_equal 1, @token_hit.size, "the refresh token was sent once"
    assert_not_includes @bearers.drop(sent), @expired, "nothing was sent with the expired token"

    remove_request_stub(timed_out)
    sign_in(McpServer.find(@connector.id)) # tenancy-ok: the test's own connector, as the person signing in again
    assert_nil @connector.reload.refresh_claim
    assert_equal "echo: hi", call_tool.dig("content", 0, "text")
  end

  test "a refresh that could not connect was never sent, so the claim is let go and the next call renews" do
    refused = stub_request(:post, "#{ORIGIN}/token").to_raise(Errno::ECONNREFUSED)
    error = nil
    report = assert_error_reported(RuntimeError) { error = assert_raises(McpServer::Renewing) { call_tool } }
    assert report.handled
    assert_equal @connector.id, report.context[:mcp_server_id]
    assert_equal "fake's sign-in is being renewed; try again in a few seconds.", error.message
    assert_nil @connector.reload.refresh_claim

    remove_request_stub(refused)
    assert_equal "echo: hi", call_tool.dig("content", 0, "text")
    assert_equal 1, @fake.token_requests.count { it["grant_type"] == "refresh_token" }
    assert_not_includes @bearers, @expired
  end

  test "a refresh token the service says was already used asks for a new sign-in" do
    @refusal = [ 400, { "content-type" => "application/json" }, [ { error: "invalid_grant" }.to_json ] ]
    assert_raises(McpServer::SignInNeeded) { call_tool }
    assert @connector.reload.sign_in_needed?
    assert_nil @connector.oauth_tokens
    assert_not_includes @bearers, @expired
  end

  # Starting a new sign-in keeps the tokens that work until it finishes (#1481), so its way out must not
  # spend them: a refresh token good once, sent then, would leave the old sign-in nothing to renew with.
  test "starting a new sign-in on a connector about to expire sends no refresh and leaves its tokens as they were" do
    expiring_soon
    working = @connector.reload.oauth_tokens

    url = @connector.sign_in_url
    assert url.start_with?("#{ORIGIN}/authorize?"), url
    assert_empty @fake.token_requests.select { it["grant_type"] == "refresh_token" }, "no refresh on the way to a new sign-in"
    assert_equal working, @connector.reload.oauth_tokens
  end

  private
    def call_tool = McpServer.find(@connector.id).call_tool("echo", { text: "hi" }) # tenancy-ok: the test's own connector, read afresh as a second request would

    # Still good, but due for renewal (McpServer::RENEW_BEFORE).
    def expiring_soon
      @connector.update!(oauth_tokens: @connector.oauth_tokens.merge("expires_at" => 50.seconds.from_now.to_i))
    end

    def sign_in(connector)
      authorize = Rack::MockRequest.new(@fake).get(connector.sign_in_url)
      connector.finish_sign_in(Rack::Utils.parse_query(URI(authorize.location).query))
      connector
    end

    # Its value raises what the work raised, so a failure names its own error.
    def in_thread(&work)
      Thread.new { ActiveRecord::Base.connection_pool.with_connection(&work) }.tap { it.report_on_exception = false }
    end

    def seconds
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      yield
      Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    end
end
