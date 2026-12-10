require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# Ask #20: an install admin sees every workspace's agents, newest first, and
# opens one's thread and status, read-only, after saying why. Each opening
# leaves a row of who, which, when and why (Agent::AdminView). To anyone else
# none of it exists.
class AdminAgentsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper

  setup do
    @bob = create_user(name: "Bob")
    @older = @bob.agents.sole
    @older.update_column(:created_at, 2.days.ago)
    @newer = @bob.personal_workspace.agents.create!(@older.attributes.slice(*%w[ user_id model thinking_level time_zone tool_names capabilities ]).merge(name: "Newer", instructions: "Help."))
    @older.conversation.messages.create!(entry_key: "m1", entry_id: 1, role: "user", content: "Book my dentist")
    @older.conversation.messages.create!(entry_key: "m2", entry_id: 2, role: "assistant", content: "Booked for Tuesday.")
  end

  test "an ordinary user finds neither the list nor an agent, and nothing is recorded" do
    sign_in_via_ajent(subject: "member", email: "member@example.com")

    get admin_agents_path
    assert_response :not_found
    get admin_agent_path(@older, reason: "curious")
    assert_response :not_found
    assert_equal 0, Agent::AdminView.count
  end

  test "an admin sees every workspace's agents, newest first" do
    sign_in_via_ajent
    with_setting(:access, :admins, %w[ operator@example.com ]) do
      get admin_agents_path
      assert_response :success
      links = css_select("#admin_agents li .ui-row__label > a").pluck("href")
      assert_operator links.index(admin_agent_path(@newer)), :<, links.index(admin_agent_path(@older))
    end
  end

  test "an admin sees recent mail that reached no one, by date, to and from, and nothing of its subject or body" do
    unrouted = inbound("maya@example.com", "nobody@agents.example", "u1").tap(&:bounced!)
    inbound("sam@example.com", "travel@agents.example", "d1").delivered!
    inbound("old@example.com", "gone@agents.example", "u0").tap(&:bounced!).update_column(:created_at, 8.days.ago)

    sign_in_via_ajent
    with_setting(:access, :admins, %w[ operator@example.com ]) do
      get admin_agents_path
      assert_response :success
      assert_select "#admin_unrouted_mail li", count: 1
      assert_select "##{dom_id(unrouted, :admin)}", text: /nobody@agents\.example.*maya@example\.com/m
      assert_select "#admin_unrouted_mail time[datetime=?]", unrouted.created_at.iso8601
      assert_no_match(/Secret plans|Meet at noon|sam@example|old@example/, response.body)
    end
  end

  test "an ordinary user never sees mail that reached no one" do
    inbound("maya@example.com", "nobody@agents.example", "u2").bounced!
    sign_in_via_ajent(subject: "member", email: "member@example.com")

    get admin_agents_path
    assert_response :not_found
    assert_no_match(/nobody@agents\.example|maya@example\.com/, response.body)
  end

  test "an admin says why before the thread shows, and each opening is recorded" do
    sign_in_via_ajent
    with_setting(:access, :admins, %w[ operator@example.com ]) do
      get admin_agent_path(@older)
      assert_response :success
      assert_select "form input[name=reason]"
      assert_no_match "Book my dentist", response.body
      assert_equal 0, Agent::AdminView.count

      get admin_agent_path(@older, reason: "Bob says it stopped answering")
      assert_response :success
      assert_match "Book my dentist", response.body
      assert_match "Booked for Tuesday.", response.body
      assert_select "#admin_agent_status", text: /idle/i

      view = Agent::AdminView.sole
      assert_equal @older, view.agent
      assert_equal "operator@example.com", view.email
      assert_equal User.find_by!(oidc_sub: "42"), view.user # tenancy-ok: the person this test signed in
      assert_equal "Bob says it stopped answering", view.reason

      get admin_agent_path(@older, reason: "Checking again")
      assert_equal 2, Agent::AdminView.count
      assert_select "#admin_agent_views li", count: 2
    end
  end

  private
    def inbound(from, to, id)
      ActionMailbox::InboundEmail.create_and_extract_message_id!(
        Mail.new(from: from, to: to, subject: "Secret plans", body: "Meet at noon.", message_id: "<#{id}@example.com>").to_s)
    end
end
