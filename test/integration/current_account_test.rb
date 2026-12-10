require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Account tenancy, step c (#840): a request knows its workspace's account as
# Current.account, nil for a workspace with none, and it carries into neither
# the next request nor a job. Read while the action runs, through a real
# sign-in, as the app itself would read it.
class CurrentAccountTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  class ReadsAccount < ApplicationJob
    cattr_accessor :seen
    def perform = self.seen = Current.account
  end

  setup do
    install_sidecar_settings
    @account = Account.create!(name: "Acorn household")
    @alice = create_user(name: "Alice")
    @acorn = Workspace.create!(name: "Acorn", account: @account)
    @acorn.memberships.create!(user: @alice, role: "owner")
    @ada = @alice.start_agent("Ada", workspace: @acorn)
    @bob = create_user(name: "Bob")
    @acorn.memberships.create!(user: @bob, role: "member")
    sign_in_via_ajent(subject: "sub-bob", email: "bob@example.com", name: "Bob")
  end
  teardown { remove_sidecar_settings }

  test "a request in a workspace with an account has that account" do
    assert_equal @account, account_during { get conversation_path(@ada.conversation) }
    assert_response :success
  end

  test "a request in a workspace with no account has none" do
    assert_nil @bob.personal_workspace.account
    assert_nil account_during { get conversation_path(@bob.personal_workspace.agents.sole.conversation) }
    assert_response :success
  end

  test "the account carries into neither the next request nor a job" do
    get conversation_path(@ada.conversation)
    assert_nil Current.account
    assert_nil account_during { get sign_in_path }
    ReadsAccount.seen = :unset
    ReadsAccount.perform_now
    assert_nil ReadsAccount.seen
  end

  private
    def account_during(&request)
      seen = :unset
      callback = ->(*) { seen = Current.account }
      ActiveSupport::Notifications.subscribed(callback, "process_action.action_controller", &request)
      seen
    end
end
