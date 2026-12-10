require "test_helper"
require_relative "../test_helpers/agent_test_helper"

class CredentialTest < ActiveSupport::TestCase
  include AgentTestHelper

  # Made up: never a real key in a test.
  CLAUDE_KEY = "sk-ant-api03-made-up-for-tests-only".freeze
  CLAUDE_SIGN_IN = "sk-ant-oat01-made-up-for-tests-only".freeze
  OPENAI_KEY = "sk-proj-made-up-for-tests-only-0123".freeze

  setup do
    @agent = create_user.agents.sole
    @agent.update_column(:model, "anthropic/claude-opus-5-5")
    @user = @agent.user
  end

  test "the secret is sealed in the database and reads back whole" do
    credential = @user.credentials.create!(kind: "anthropic_key", name: "Claude API key", secret: { "key" => CLAUDE_KEY })

    raw = Credential.connection.select_value("SELECT secret FROM credentials WHERE id = #{credential.id}")
    assert_not_includes raw, CLAUDE_KEY
    assert_equal({ "key" => CLAUDE_KEY }, credential.reload.secret)
    assert_not Credential.type_for_attribute(:secret).support_unencrypted_data?, "plaintext is never read as a secret"
  end

  test "a person, a workspace or an assistant owns one, and it goes with its owner" do
    owners = [ @user, @agent.workspace, @agent ]
    owners.each { it.credentials.create!(kind: "openai_key", name: "OpenAI API key", secret: { "key" => OPENAI_KEY }) }

    assert_equal owners.map { it.class.name }.sort, Credential.pluck(:owner_type).sort
    assert_difference -> { Credential.count }, -1 do
      @agent.destroy!
    end
  end

  test "the secret never shows in inspect or logs" do
    credential = @agent.credentials.create!(kind: "anthropic_key", name: "Claude API key", secret: { "key" => CLAUDE_KEY })

    assert_not_includes credential.inspect, CLAUDE_KEY
    assert_includes Credential.filter_attributes, :secret
  end

  test "a kind it doesn't know, a key that isn't its kind's, a missing secret and a repeated name are refused" do
    assert_not @user.credentials.build(kind: "ai_gateway", name: "x", secret: { "key" => CLAUDE_KEY }).valid?
    assert_not @user.credentials.build(kind: "openai_key", name: "x", secret: nil).valid?
    assert_not @user.credentials.build(kind: "anthropic_key", name: "x", secret: { "key" => CLAUDE_SIGN_IN }).valid?, "a sign-in token is not an API key"
    assert_not @user.credentials.build(kind: "claude_sub", name: "x", secret: { "key" => CLAUDE_KEY }).valid?, "nor an API key a sign-in"
    assert_not @user.credentials.build(kind: "openai_key", name: "x", secret: { "key" => CLAUDE_KEY }).valid?, "nor a Claude key OpenAI's"

    @user.credentials.create!(kind: "openai_key", name: "Work", secret: { "key" => OPENAI_KEY })
    assert_not @user.credentials.build(kind: "openai_key", name: " Work ", secret: { "key" => OPENAI_KEY }).valid?
  end

  test "its own wins over its workspace's, which wins over the workspace owner's" do
    owner = @agent.workspace.owner
    assert_equal add(owner, "Account"), @agent.thinking_credential_for
    assert_equal add(@agent.workspace, "Workspace"), @agent.thinking_credential_for
    assert_equal add(@agent, "Assistant"), @agent.thinking_credential_for
    assert_equal @agent.thinking_credential_for, @agent.thinking_credential
  end

  test "only a credential that suits the model counts: an OpenAI key is no Claude credential, nor a Claude one GPT's" do
    openai = @agent.credentials.create!(kind: "openai_key", name: "OpenAI API key", secret: { "key" => OPENAI_KEY })

    assert_nil @agent.thinking_credential_for("anthropic/claude-opus-5-5")
    assert_nil @agent.thinking_credential_for("anthropic-api/claude-opus-5-5")
    assert_equal openai, @agent.thinking_credential_for("openai-codex/gpt-5.5")

    claude = add(@agent.workspace.owner, "Account")
    assert_equal claude, @agent.thinking_credential_for("anthropic/claude-opus-5-5"), "the owner's Claude key, though the agent has a key of its own"
    assert_equal openai, @agent.thinking_credential_for("openai/gpt-5.5")
    assert_nil @agent.thinking_credential_for("gateway/bedrock/claude-opus-5-5"), "the AI gateway is the install's alone"
    assert_nil @agent.thinking_credential_for("local/stand-in")
  end

  test "another account's credential is never found" do
    add(create_user(name: "Maya"), "Maya's")

    assert_nil @agent.thinking_credential_for
  end

  test "someone else in the workspace never lends their personal credential" do
    robin = create_user(name: "Robin")
    @agent.workspace.memberships.create!(user: robin, role: "member")
    add(robin, "Robin's")

    assert_nil @agent.thinking_credential_for
  end

  private
    def add(owner, name)
      owner.credentials.create!(kind: "anthropic_key", name:, secret: { "key" => CLAUDE_KEY })
    end
end
