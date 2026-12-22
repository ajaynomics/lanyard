require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/email_test_helper"
require_relative "../../test_helpers/bluebubbles_test_helper"

class Agents::PermissionsControllerTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include EmailTestHelper
  include BluebubblesTestHelper

  setup do
    install_sidecar_settings
    install_email_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: test reads the person it signed in
    @conversation = create_conversation(@agent)
    stub_request(:post, %r{#{SIDECAR}/v1/conversations/12/wakes}).to_return(body: { rung: true }.to_json)
  end
  teardown do
    remove_sidecar_settings
    remove_email_settings
  end

  test "the page says when the install allows everything" do
    @agent.update!(own_instruction_approval: false)
    get agent_permissions_path(@agent)
    assert_select ".ui-group__help", text: /asks you first/
    with_setting(:app, :approvals, "allow") { get agent_permissions_path(@agent) }
    assert_select ".ui-group__help", text: /This install allows everything: Assistant does all of it without asking you/
    with_setting(:app, :approvals, "everything") { get agent_permissions_path(@agent) }
    assert_select ".ui-group__help", text: /This install approves everything: Assistant does all of it without asking you, even delete document, disconnect connector, and add routine\. That includes what reaches other people or their accounts: send email\. To ask outside for sign in it still asks every time\. Each call is still recorded in its thread/
  end

  # Under Approve everything, a calendar delete asks only off the agent's own calendars (#1573), said in the approved words
  # not in the list that asks every time. Every other policy still asks for each one.
  test "where the install approves everything, a calendar delete is said apart: it asks only off its own calendars" do
    # The calendar tools come with a calendar (Agent#calendar?, Tool::Catalog::CALENDAR), not by name.
    @agent.update!(own_instruction_approval: false, caldav_username: "agent-1", caldav_password: "app-password")
    with_setting(:caldav, :url, "https://caldav.example.test") do
      assert @agent.calendar?
      with_setting(:app, :approvals, "everything") { get agent_permissions_path(@agent) }
      assert_select ".ui-group__help", text: /#{Regexp.escape(OWN_CALENDARS)}/, count: 1
      assert_select ".ui-group__help", text: /To ask outside for sign in it still asks every time\./
      assert_no_match(/calendar delete/, css_select(".ui-group__help").text)

      { "allow" => /To [^.]*calendar delete[^.]* it still asks every time\./, "others" => /To [^.]*calendar delete[^.]* it still asks every time\./,
        "ask" => /To [^.]*calendar delete[^.]* it asks every time; these are never/ }.each do |policy, still_asks|
        with_setting(:app, :approvals, policy) { get agent_permissions_path(@agent) }
        assert_select ".ui-group__help", { text: still_asks }, policy
        assert_no_match(/#{Regexp.escape(OWN_CALENDARS)}/, response.body, policy)
      end
    end
  end

  # The approved words, as written.
  OWN_CALENDARS = "It saves events, and deletes them on its own calendars, without asking. It asks first when an email would go to a " \
    "guest outside your team, unless you said Always for every outside guest on it. Cancelling an event with outside guests " \
    "always asks, and so does deleting on a calendar that isn’t its own."
  UNSEEN_GUESTS = "If it can’t see who’s invited to an event, it asks before touching it, even if you said Always."
  SIGN_INS = [ "With a matching sign-in listed here, your assistant fills it in without asking, unless it works for someone else. " \
    "Without one, it asks first, unless you approve everything.",
    "If you choose Approve everything, it also answers security questions and types passwords into the boxes it picks, " \
    "without asking. With any other choice, those ask every time. An assistant working for someone else always asks you first.",
    "It only fills these in on that site’s own secure pages, and only in boxes a person can see. If a password it types into " \
    "boxes it picks shows anywhere else on the page, it clears them." ].freeze
  WORKS_FOR = "This assistant works for Lee. It always asks you before using your saved sign-ins or keys, or asking someone outside " \
    "your team for a sign-in, even if you approve everything. The rest follows the settings on this page."
  WHATEVER = "Whatever you pick here, it asks before deleting email and before texting a number that isn’t a contact or teammate " \
    "and hasn’t texted it first. Only you can approve a change to its settings. If you approve everything, free changes go ahead without asking."
  POLICIES = %w[ everything allow others ask ].freeze

  # Every help line on the page, each squished to one line, as the person reads it.
  def help_lines = css_select(".ui-group__help").map { it.text.squish }

  def with_calendar(&)
    @agent.update!(caldav_username: "agent-1", caldav_password: "app-password")
    with_setting(:caldav, :url, "https://caldav.example.test") { assert @agent.calendar?; yield }
  end

  test "the saved sign-ins section says, in the approved words, when a fill asks" do
    get agent_permissions_path(@agent)
    section = css_select("section[aria-labelledby=saved_sign_in_grants] .ui-group__help").map { it.text.squish }
    # Three lines lead the section, then its list or its empty line (kept as it was).
    assert_equal SIGN_INS + [ "No saved sign-ins are allowed without asking." ], section
    assert_no_match(/exact saved sign-in on an exact HTTPS origin|named password boxes always ask/, response.body)
  end

  test "an assistant working for someone else says so first, under every policy; one working for its owner never does" do
    POLICIES.each do |policy|
      with_setting(:app, :approvals, policy) { get agent_permissions_path(@agent) }
      assert_no_match(/This assistant works for/, response.body, policy)
    end
    @agent.update!(assignee: create_user(name: "Lee"))
    POLICIES.each do |policy|
      with_setting(:app, :approvals, policy) { get agent_permissions_path(@agent) }
      assert help_lines.any? { it.start_with?(WORKS_FOR) || it.include?("everything. #{WORKS_FOR}") }, "#{policy}: #{help_lines}"
      assert_no_match(/does all of it without asking you/, response.body, policy)
    end
    # What reaches other people still goes unasked for it; only the saved items line 2 names change.
    with_setting(:app, :approvals, "everything") { get agent_permissions_path(@agent) }
    assert help_lines.any? { it.include?("approves everything. #{WORKS_FOR} That includes what reaches other people or their accounts:") }, help_lines.inspect
  end

  test "the calendar lines are said only where everything is approved, and only for an assistant with its own calendar" do
    with_setting(:app, :approvals, "everything") { get agent_permissions_path(@agent) }
    assert_not help_lines.any? { it.include?(OWN_CALENDARS) || it.include?(UNSEEN_GUESTS) }, "no calendar, no calendar lines"
    with_calendar do
      with_setting(:app, :approvals, "everything") { get agent_permissions_path(@agent) }
      assert_equal 1, help_lines.count { it.include?(OWN_CALENDARS) }
      assert_equal 1, help_lines.count { it.include?(UNSEEN_GUESTS) }
      %w[ allow others ask ].each do |policy|
        with_setting(:app, :approvals, policy) { get agent_permissions_path(@agent) }
        assert_not help_lines.any? { it.include?(OWN_CALENDARS) || it.include?(UNSEEN_GUESTS) }, policy
      end
    end
  end

  test "the page says under every policy, for an assistant assigned or not, what asks whatever is picked" do
    [ nil, create_user(name: "Lee") ].each do |assignee|
      @agent.update!(assignee:)
      POLICIES.each do |policy|
        with_setting(:app, :approvals, policy) { get agent_permissions_path(@agent) }
        assert_equal 1, help_lines.count(WHATEVER), "#{policy}, assigned: #{assignee.present?}"
      end
    end
  end

  test "where the install approves everything it names what reaches other people unasked" do
    install_bluebubbles_settings
    @agent.update!(tool_names: @agent.tool_names | %w[ imessage_send ])
    with_setting(:app, :approvals, "everything") { get agent_permissions_path(@agent) }
    assert_select ".ui-group__help", text: /That includes what reaches other people or their accounts: .*iMessage send/
    get agent_permissions_path(@agent)
    assert_select ".ui-group__help", text: /reaches other people/, count: 0
  ensure
    remove_bluebubbles_settings
  end

  test "it names what asks every time, and that approving everything covers it" do
    @agent.update!(own_instruction_approval: false)
    install_bluebubbles_settings
    @agent.update!(tool_names: @agent.tool_names | %w[ imessage_send ])
    with_setting(:app, :approvals, "allow") { get agent_permissions_path(@agent) }
    assert_select ".ui-group__help", text: /To iMessage send, delete document, disconnect connector, add routine, and ask outside for sign in it still asks every time\./
    assert_select "section[aria-labelledby=saved_sign_in_grants]", text: /Without one, it asks first, unless you approve everything\./
    with_setting(:app, :approvals, "everything") { get agent_permissions_path(@agent) }
    # Under Approve everything the steps #1583 made ask every time elsewhere run unasked too, and the page names them all
    # only asking outside for sign in, which still asks, is left out.
    assert_select ".ui-group__help", text: /without asking you, even iMessage send, delete document, disconnect connector, and add routine\./
  ensure
    remove_bluebubbles_settings
  end

  test "the card offers once, always for the agent, always with the recipient, and deny" do
    invocation = send_email("hotel@acme.example")
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/12}).to_return(body: { status: "waiting", entries: [], more: false }.to_json)
    @conversation.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "",
      tool_calls: [ { "id" => invocation.call_id, "name" => "send_email" } ])

    get conversation_path(@conversation)

    assert_equal [ "Allow once", "Always for this agent", "Always with hotel@acme.example", "Deny" ],
      css_select(".approval .ui-card__actions button").map { it.text.strip }
  end

  test "what Always covers comes from the call, not the form" do
    invocation = send_email("hotel@acme.example")

    post conversation_invocation_approval_path(@conversation, invocation),
      params: { decision: "approve", always: "recipient", recipient: "anyone@elsewhere.example", tool_name: "change_yourself" }

    assert_redirected_to conversation_path(@conversation)
    assert_equal [ [ "send_email", "hotel@acme.example" ] ], @agent.permissions.pluck(:tool_name, :recipient)
  end

  test "an Always the call does not offer is refused, and nothing is decided" do
    invocation = @conversation.invocations.create!(task_id: "7", call_id: "c9", tool_name: "change_yourself",
      arguments: { "name" => "Sam" }, digest: "d", state: :awaiting_person, expires_at: 1.hour.from_now)

    post conversation_invocation_approval_path(@conversation, invocation), params: { decision: "approve", always: "agent" }

    assert_response :bad_request
    assert invocation.reload.awaiting_person?
    assert_empty @agent.permissions
  end

  test "the agent's page lists each Always, and removing one makes it ask again" do
    every = @agent.permissions.create!(tool_name: "forget_note", granted_by: @agent.user)
    @agent.permissions.create!(tool_name: "send_email", recipient: "hotel@acme.example", granted_by: @agent.user)

    get agent_permissions_path(@agent)
    assert_select "#permissions li", 2
    assert_select "#permissions li", /Forget note\s*Every time · added/
    assert_select "#permissions li", /Send email\s*With hotel@acme.example · added/
    assert_select "#permissions button[data-turbo-confirm=?]", "Ask again before send email with hotel@acme.example?", "Remove"
    assert_select "#permissions .ui-group__help", /To change yourself, delete document, disconnect connector, save skill, archive skill, change settings, add routine, and ask outside for sign in it asks every time/

    delete agent_permission_path(@agent, every)
    assert_redirected_to agent_permissions_path(@agent)
    assert_equal [ "send_email" ], @agent.permissions.pluck(:tool_name)
  end

  test "another person's agent's Always is not found" do
    theirs = create_user(name: "Mallory").agents.sole
    permission = theirs.permissions.create!(tool_name: "forget_note", granted_by: theirs.user)

    delete agent_permission_path(theirs, permission)

    assert_response :not_found
    assert Permission.exists?(permission.id) # tenancy-ok: the test checks the record survived
  end

  private
    def send_email(to)
      arguments = { "to" => [ to ], "subject" => "Friday", "body" => "Two nights." }
      payload = invocation_payload(@conversation, tool: "send_email", arguments: arguments, call_id: "c1")
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: "c1", tool: "send_email", arguments: arguments, digest: payload[:digest])
      @conversation.invocations.find_by!(call_id: "c1")
    end
end
