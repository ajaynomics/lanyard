require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class McpClientSecretSetupTest < ActiveSupport::TestCase
  include AgentTestHelper

  SECRET = "synthetic nonfunctional client setup value"
  MCP_URL_CLIO = McpServer::Clio::URL

  setup do
    @owner = create_user(name: "Owner")
    @conversation = @owner.agents.sole.conversation
    @connector = add_connector
  end

  test "one fill writes only the encrypted client field and does not start sign-in" do
    setup, token = McpClientSecretSetup.issue!(@connector, by: @owner)
    assert_not_equal token, setup.token_digest
    assert_equal setup, McpClientSecretSetup.find_by_token(token)
    assert setup.fill!(secret: SECRET)
    assert_equal SECRET, @connector.reload.oauth_client.fetch("client_secret")
    assert_equal "client_secret_post", @connector.oauth_client.fetch("token_endpoint_auth_method")
    assert_nil @connector.oauth_pending
    assert_nil @connector.oauth_tokens
    ciphertext = @connector.ciphertext_for(:oauth_client)
    assert_not_includes ciphertext, SECRET
    assert_not setup.reload.fill!(secret: "second synthetic value")
    assert_equal SECRET, @connector.reload.oauth_client.fetch("client_secret")
  end

  test "expired and superseded setups never change the connector" do
    expired, = McpClientSecretSetup.issue!(@connector, by: @owner)
    expired.update!(expires_at: 1.second.ago)
    assert_not expired.fill!(secret: SECRET)
    stale, = McpClientSecretSetup.issue!(@connector, by: @owner)
    @connector.update!(url: "https://new.example.org/mcp")
    assert_not stale.fill!(secret: SECRET)
    assert_nil @connector.reload.oauth_client["client_secret"]
  end

  test "a setup names one conversation connector and another member cannot issue for it" do
    outsider = create_user(name: "Outsider")
    setup, = McpClientSecretSetup.issue!(@connector, by: @owner)
    assert_nil McpClientSecretSetup.find_by_token("invalid")
    assert_raises(ActiveRecord::RecordNotFound) { McpClientSecretSetup.issue!(@connector, by: outsider) }
    global = add_connector(conversation: nil, name: "global")
    assert_raises(ActiveRecord::RecordNotFound) { McpClientSecretSetup.issue!(global, by: @owner) }
    other = add_connector(name: "other")
    assert setup.fill!(secret: SECRET)
    assert_nil other.reload.oauth_client["client_secret"]
  end

  test "different links do not overwrite the first secret" do
    first, = McpClientSecretSetup.issue!(@connector, by: @owner)
    second, = McpClientSecretSetup.issue!(@connector, by: @owner)
    assert first.fill!(secret: SECRET)
    assert_not second.fill!(secret: "competing synthetic value")
    assert_raises(ActiveRecord::RecordNotFound) { McpClientSecretSetup.issue!(@connector.reload, by: @owner) }
    assert_equal SECRET, @connector.reload.oauth_client.fetch("client_secret")
  end

  test "no link for a connector that isn't waiting for a pasted client's secret" do
    {
      "switched off" => -> { @connector.update!(enabled: false) },
      "the agent's own Clio listing" => -> { @connector.update!(url: MCP_URL_CLIO, vault_entry: "Clio app") },
      "an office connector" => -> { @connector.update!(install: "wiki") },
      "signed in by a header" => -> { @connector.update!(headers: { "Authorization" => "Bearer synthetic" }) },
      "in the middle of signing in" => -> { @connector.update!(oauth_pending: { "state" => "synthetic" }) },
      "already signed in" => -> { @connector.update!(oauth_tokens: { "access_token" => "synthetic" }) },
      "with no client id pasted" => -> { @connector.update!(oauth_client: { "token_endpoint_auth_method" => "none" }) },
      "whose agent moved to another workspace" => -> { @conversation.agent.update!(workspace: Workspace.make(name: "Elsewhere", owner: @owner)) },
      "in a self-serve workspace" => -> { @owner.personal_workspace.update!(self_serve: true) }
    }.each do |why, change|
      @connector = add_connector(name: "c#{why.hash.abs}")
      setup, = McpClientSecretSetup.issue!(@connector, by: @owner)
      change.call
      assert_raises(ActiveRecord::RecordNotFound, why) { McpClientSecretSetup.issue!(@connector.reload, by: @owner) }
      assert_not setup.fill!(secret: SECRET), why
      assert_nil @connector.reload.oauth_client["client_secret"], why
    ensure
      @owner.personal_workspace.update!(self_serve: false)
      @conversation.agent.update!(workspace: @owner.personal_workspace)
    end
  end

  test "in a shared workspace only the connector's own member or the owner may make its link" do
    workspace = Workspace.make(name: "Team", owner: @owner)
    adder, other = create_user(name: "Adder"), create_user(name: "Other")
    workspace.memberships.create!(user: adder, role: "member")
    workspace.memberships.create!(user: other, role: "member")
    connector = workspace.mcp_servers.create!(user: adder, conversation: adder.start_agent("Iris", workspace:).conversation,
      url: "https://connector.example.org/mcp", name: "shared", oauth_client: { "client_id" => "synthetic-public-client" })

    assert_raises(ActiveRecord::RecordNotFound) { McpClientSecretSetup.issue!(connector, by: other) }
    assert McpClientSecretSetup.issue!(connector, by: @owner)
    setup, = McpClientSecretSetup.issue!(connector, by: adder)
    workspace.memberships.find_by!(user: adder).destroy!
    assert_raises(ActiveRecord::RecordNotFound) { McpClientSecretSetup.issue!(connector, by: adder) }
    assert_not setup.fill!(secret: SECRET), "the link of a member who left fills nothing"
  end

  test "a secret is filled only as one line of text within 4 KB" do
    setup, = McpClientSecretSetup.issue!(@connector, by: @owner)
    [ "", "   ", "two\nlines", "tab\tinside", "x" * (McpClientSecretSetup::MAX_SECRET_BYTES + 1), "\xFF\xFE".dup.force_encoding("UTF-8") ].each do |secret|
      assert_not setup.fill!(secret: secret), secret.inspect
    end
    assert_nil setup.reload.used_at, "a refused secret spends nothing"
    assert setup.fill!(secret: "x" * McpClientSecretSetup::MAX_SECRET_BYTES)
  end

  private
    def add_connector(conversation: @conversation, name: "example")
      @owner.personal_workspace.mcp_servers.create!(user: @owner, conversation:, url: "https://connector.example.org/mcp", name:,
        oauth_client: { "client_id" => "synthetic-public-client", "token_endpoint_auth_method" => "none" })
    end
end
