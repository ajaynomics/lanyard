require "test_helper"
require "rake"
require_relative "../../test_helpers/agent_test_helper"

# users:purge, which removes one test sign-up and all only it owns, so the same
# sign-in can sign up again from scratch: a dry run first, ids and counts only.
class UsersPurgeTaskTest < ActiveSupport::TestCase
  include AgentTestHelper
  include ActiveJob::TestHelper

  ENV_KEYS = %w[ EMAIL USER_IDS DRY_RUN EXCEPT_USER_IDS EXCEPT_AGENT_IDS ].freeze

  setup do
    Rails.application.load_tasks unless Rake::Task.task_defined?("users:purge")
    install_sidecar_settings
    @tester = create_user(name: "Tester", email: "tester@example.test")
    @agent = @tester.agents.sole
    @workspace = @agent.workspace
    @order = PhoneNumberOrder.create!(number: "6045550101", state: "ordered", agent: @agent)
    @other = create_user(name: "Other", email: "other@example.test")
  end
  teardown { remove_sidecar_settings }

  test "a dry run writes nothing and says what would go, by table, and what is left upstream" do
    output = run_task(EMAIL: "tester@example.test", DRY_RUN: "1")

    assert_match(/^Would purge 1 user: #{@tester.id}$/, output)
    assert_match(/^  users: 1$/, output)
    assert_match(/^  workspaces: 1$/, output)
    assert_match(/^  agents: 1$/, output)
    assert_match(/^Left upstream: 0 OAuth connectors, 0 Concourse identities, 0 mailboxes$/, output)
    assert_no_match(/tester@example\.test|Tester/, output, "ids and counts only")
    assert User.exists?(@tester.id) && Agent.exists?(@agent.id) && Workspace.exists?(@workspace.id)
    assert_equal [ @agent.id, "ordered" ], [ @order.reload.agent_id, @order.state ]
  end

  test "the real run removes the person, their workspace and agent, frees the number and reads back nothing left" do
    output = run_task(EMAIL: "tester@example.test")

    assert_match(/^Purged 1 user: #{@tester.id}$/, output)
    assert_match(/^Read back: 0 users, 0 workspaces, 0 agents, 0 users with that email$/, output)
    assert_not User.exists?(@tester.id)
    assert_not Workspace.exists?(@workspace.id)
    assert_not Agent.exists?(@agent.id)
    assert_equal [ nil, "spare" ], [ @order.reload.agent_id, @order.state ], "the number goes back to the pool"
    assert User.exists?(@other.id) && @other.agents.any?, "no one else is touched"
  end

  test "an agent's Sprites are removed before the person goes, and no job is left that needs them" do
    @agent.create_computer!(provider: "sprites", state: "on")
    @agent.conversation.update!(durable_id: "12")
    removed = stub_request(:delete, "#{SIDECAR}/v1/conversations/12/computer").with(query: hash_including({})).to_return(body: "{}")

    run_task(USER_IDS: @tester.id.to_s)

    assert_requested removed, times: 1
    assert_not User.exists?(@tester.id)
    assert_no_enqueued_jobs only: ComputerRemovalJob
    assert_enqueued_with job: ConversationForgetJob, args: [ @tester.id, @agent.id, %w[ 12 ] ]
  end

  test "a Sprite that can't be removed leaves the person as they were" do
    @agent.create_computer!(provider: "sprites", state: "on")
    @agent.conversation.update!(durable_id: "12")
    stub_request(:delete, "#{SIDECAR}/v1/conversations/12/computer").with(query: hash_including({})).to_return(status: 503, body: "{}")

    assert_raises(DurableAssistants::PiDurable::Client::Error) { run_task(USER_IDS: @tester.id.to_s) }
    assert User.exists?(@tester.id) && Agent.exists?(@agent.id)
  end

  test "refused, writing nothing: a shared workspace, an excepted person or agent, others' records that name them" do
    shared = Workspace::Membership.create!(workspace: @workspace, user: @other, role: "member")
    assert_refused "shares a workspace", USER_IDS: @tester.id.to_s
    shared.destroy!

    assert_refused "is excepted", USER_IDS: @tester.id.to_s, EXCEPT_USER_IDS: "#{@other.id},#{@tester.id}"
    assert_refused "has an excepted agent", USER_IDS: @tester.id.to_s, EXCEPT_AGENT_IDS: @agent.id.to_s

    @other.agents.sole.permissions.create!(tool_name: "send_email", recipient: "", granted_by: @tester)
    assert_refused "is still named by", USER_IDS: @tester.id.to_s
  end

  test "refused, writing nothing: an agent they made in another's workspace, which a purge would destroy" do
    theirs = @other.agents.sole.workspace.agents.create!(user: @tester, name: "Helper", instructions: "x", model: @agent.model)

    assert_refused "made an agent in another's workspace", USER_IDS: @tester.id.to_s
    assert Agent.exists?(theirs.id) && User.exists?(@other.id) && @other.agents.any?
  end

  test "refused, writing nothing and queuing nothing: an agent with a Campfire bot" do
    @agent.create_campfire_bot!(bot_key: "4-abc123")

    assert_no_enqueued_jobs { assert_refused "has a Campfire bot", USER_IDS: @tester.id.to_s }
    assert @agent.reload.campfire_bot
  end

  test "refused, writing nothing: an agent with a running helper" do
    @agent.conversation.helpers.create!(call_id: "toolu_h", task: "Find a hotel.")

    assert_refused "has a running helper", USER_IDS: @tester.id.to_s
    assert @agent.conversation.helpers.running.exists?
  end

  test "a real run that leaves anything behind says so and fails" do
    User::Purge.alias_method :real_purge!, :purge!
    User::Purge.define_method(:purge!) { nil } # a purge that removes nothing, so the read-back finds it all
    output, error = capture_io { assert_raises(SystemExit) { invoke(USER_IDS: @tester.id.to_s) } }

    assert_match(/^Read back: 1 users, 1 workspaces, 1 agents, 1 users with that email$/, output)
    assert_match "Not all gone", error
  ensure
    User::Purge.alias_method :purge!, :real_purge!
    User::Purge.remove_method :real_purge!
  end

  test "an email that more than one person has, or none, is refused; USER_IDS names them" do
    User.create!(oidc_sub: "sub-twin", email: "tester@example.test")
    assert_raises(SystemExit) { run_task(EMAIL: "tester@example.test") }
    assert_raises(SystemExit) { run_task(EMAIL: "nobody@example.test") }
    assert_raises(SystemExit) { run_task }
    assert User.exists?(@tester.id)
  end

  test "an approved invitation to their email elsewhere is said plainly and left" do
    invitation = @other.agents.sole.workspace.invitations.create!(email: "tester@example.test", inviter: @other, approver: @other, approved_at: Time.current)
    own = @workspace.invitations.new(email: "tester@example.test", inviter: @tester, approver: @tester, approved_at: Time.current)
    own.save!(validate: false) # one to their own workspace, taken up: it goes with the workspace, so it isn't listed

    output = run_task(EMAIL: "tester@example.test", DRY_RUN: "1")

    assert_match(/^Approved invitations to their email: 1 \(#{invitation.id}\); signing up again won't be a fresh self-serve sign-up$/, output)
    assert Workspace::Invitation.exists?(invitation.id) # tenancy-ok: the test's own invitation
  end

  test "an unexpected error while counting rows raises loudly instead of reading as a refusal" do
    User::Purge.alias_method :real_counts, :counts
    User::Purge.define_method(:counts) { raise RuntimeError, "database broke" }

    begin
      assert_raises(RuntimeError) { capture_io { invoke(USER_IDS: @tester.id.to_s) } }
    rescue SystemExit => problem
      flunk "Expected RuntimeError to raise loudly, got SystemExit (#{problem.status})"
    end
  ensure
    User::Purge.alias_method :counts, :real_counts
    User::Purge.remove_method :real_counts
  end

  private
    def run_task(**env) = capture_io { invoke(**env) }.join

    def invoke(**env)
      saved = ENV.to_h.slice(*ENV_KEYS)
      ENV_KEYS.each { ENV.delete(it) }
      env.each { |key, value| ENV[key.to_s] = value.to_s }
      Rake::Task["users:purge"].execute
    ensure
      ENV_KEYS.each { ENV.delete(it) }
      saved.each { |key, value| ENV[key] = value }
    end

    def assert_refused(reason, **env)
      _, error = capture_io { assert_raises(SystemExit) { invoke(**env) } }
      assert_match(/Refused #{@tester.id}: #{reason}/, error)
      assert User.exists?(@tester.id) && Agent.exists?(@agent.id) && Workspace.exists?(@workspace.id)
    end
end
