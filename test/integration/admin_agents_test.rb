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
    post admin_agent_views_path(@older), params: { admin_view: { reason: "curious" } }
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

  test "an admin says why in the form's body, never the address, and each opening is one row" do
    sign_in_via_ajent
    with_setting(:access, :admins, %w[ operator@example.com ]) do
      get admin_agent_path(@older, reason: "Bob says it stopped answering")
      assert_response :success
      assert_select "form#admin_agent_reason[method=post] input[name='admin_view[reason]']"
      assert_no_match "Book my dentist", response.body
      assert_equal 0, Agent::AdminView.count

      log = logged { post admin_agent_views_path(@older), params: { admin_view: { reason: "Bob says it stopped answering" } } }
      assert_match "Parameters", log
      assert_no_match "Bob says", log
      view = Agent::AdminView.sole
      assert_redirected_to admin_agent_view_path(@older, view)
      assert_equal [ @older, "operator@example.com", User.find_by!(oidc_sub: "42"), "Bob says it stopped answering" ], # tenancy-ok: the person this test signed in
        [ view.agent, view.email, view.user, view.reason ]

      follow_redirect!
      assert_match "Book my dentist", response.body
      assert_match "Booked for Tuesday.", response.body
      assert_select "turbo-cable-stream-source[channel='Turbo::StreamsChannel'][signed-stream-name=?]",
        Turbo::StreamsChannel.signed_stream_name([ @older.conversation, :admin ])
      assert_select "#admin_agent_status", text: /idle/i
      get admin_agent_view_path(@older, view)
      assert_match "Book my dentist", response.body
      assert_equal 1, Agent::AdminView.count, "seeing the same opening again is not another opening"

      post admin_agent_views_path(@older), params: { admin_view: { reason: "Checking again" } }
      follow_redirect!
      assert_select "#admin_agent_views li", count: 2
      post admin_agent_views_path(@older), params: { admin_view: { reason: " " } }
      assert_response :unprocessable_content
      assert_equal 2, Agent::AdminView.count
    end
  end

  test "an opening shows the thread only to its own admin, for its own agent, for an hour" do
    sign_in_via_ajent
    with_setting(:access, :admins, %w[ operator@example.com ]) do
      mine = Agent::AdminView.create!(agent: @older, user: User.find_by!(oidc_sub: "42"), email: "operator@example.com", reason: "Support") # tenancy-ok: the person this test signed in
      theirs = Agent::AdminView.create!(agent: @older, user: @bob, email: "bob@example.com", reason: "Support")

      get admin_agent_view_path(@older, theirs)
      assert_redirected_to admin_agent_path(@older)
      get admin_agent_view_path(@newer, mine)
      assert_redirected_to admin_agent_path(@newer)
      travel Agent::AdminView::OPEN_FOR + 1.second
      get admin_agent_view_path(@older, mine)
      assert_redirected_to admin_agent_path(@older)
      assert_equal 2, Agent::AdminView.count
    end
  end

  private
    def logged
      io = StringIO.new
      previous, ActionController::Base.logger = ActionController::Base.logger, ActiveSupport::Logger.new(io)
      yield
      io.string
    ensure
      ActionController::Base.logger = previous
    end

    def inbound(from, to, id)
      ActionMailbox::InboundEmail.create_and_extract_message_id!(
        Mail.new(from: from, to: to, subject: "Secret plans", body: "Meet at noon.", message_id: "<#{id}@example.com>").to_s)
    end
end
