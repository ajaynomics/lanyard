require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# A walk-through: a self-serve owner's Permissions page was not found.
# Hers is a plain list of what she answered "Always" to, in the approved words:
# what and since when, each with Ask me first. Nothing is granted from it,
# and her assistant's page links to it. Another owner's rules are not found.
class SelfServePermissionsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include EmailTestHelper
  include VoipmsTestHelper

  setup do
    install_sidecar_settings
    install_email_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the test reads the person it signed in
    @agent.update!(name: "Jane", time_zone: "Pacific Time (US & Canada)")
    @agent.workspace.update!(self_serve: true)
    @conversation = create_conversation(@agent)
    stub_request(:post, %r{#{SIDECAR}/v1/conversations/12/wakes}).to_return(body: { rung: true }.to_json)
  end

  teardown do
    remove_sidecar_settings
    remove_email_settings
  end

  test "her assistant's page links to the list of what she always allows" do
    get agent_path(@agent)
    assert_select "a[href=?]", agent_permissions_path(@agent), text: "What Jane does without asking"
  end

  test "her Always answers in the approved words: what, since when, each with Ask me first, and nothing to grant" do
    travel_to Time.utc(2026, 12, 7, 23) do # 15:00 on 7 Dec in Los Angeles
      @agent.permissions.create!(tool_name: "send_email", granted_by: @agent.user)
      @agent.permissions.create!(tool_name: "send_text", granted_by: @agent.user)
      @agent.permissions.create!(tool_name: "send_email", recipient: "robin@example.com", granted_by: @agent.user)
      @agent.permissions.create!(tool_name: "send_text", recipient: "6475550123", granted_by: @agent.user)
    end

    get agent_permissions_path(@agent)

    assert_response :success
    assert_select "h1", "What Jane does without asking"
    rows = css_select("#permissions li").map { it.text.squish }
    assert_equal [ "Email anyone Since 7 Dec 2026 Ask me first", "Text anyone Since 7 Dec 2026 Ask me first",
      "Email robin@example.com Since 7 Dec 2026 Ask me first", "Text (647) 555-0123 Since 7 Dec 2026 Ask me first" ], rows
    assert_select "#permissions .ui-group__help", text: "Tap “Ask me first” on one, and Jane checks with you before she does it next time."
    @agent.permissions.each do |permission|
      assert_select "##{dom_id(permission)} form[action=?][method=post] input[name=_method][value=delete]", agent_permission_path(@agent, permission)
    end
    assert_select "input[type=checkbox], select, [role=switch]", count: 0
    assert_select "#sending_approvals, #approval_changes, #instruction_change_permissions", count: 0
  end

  # An empty list said "Payments always ask. Sign-ins ask too" twice; the page note says it once.
  test "with none, it says how one is made, and says once that payments and sign-ins ask" do
    get agent_permissions_path(@agent)
    assert_select "#permissions li", count: 0
    assert_select "#permissions p", text: "Nothing here yet. When Jane asks before doing something, choose “Always, for Jane” and she won’t ask before doing " \
      "that kind of thing again. “Always, with …” on an email or a text covers only the people it names, each on their own. Each shows up here."
    assert_equal 1, response.body.scan("Payments always ask. Sign-ins ask too").size
  end

  test "Always on a card, then Ask me first here: her next send asks again" do
    # She writes from her address, which a self-serve agent has under her username (Agent#email_address).
    @agent.user.update!(username: "owner")
    first = send_email("robin@example.com", call_id: "c1")
    post conversation_invocation_approval_path(@conversation, first), params: { decision: "approve", always: "recipient" }
    assert first.reload.approved?
    assert_not send_email("robin@example.com", call_id: "c2").awaiting_person?, "Always lets the next one go"

    get agent_section_path(@agent, :permissions)
    assert_select "#permissions li", text: /Email robin@example.com/
    delete agent_permission_path(@agent, @agent.permissions.sole)
    assert_redirected_to agent_section_path(@agent, :permissions)
    assert_equal "Done. Jane will ask you first next time.", flash[:notice]
    assert_empty @agent.permissions.reload

    assert send_email("robin@example.com", call_id: "c3").awaiting_person?, "after Ask me first, it asks again"
  end

  test "her card's Always for every one says Always, not our word for her" do
    @agent.user.update!(username: "owner")
    invocation = send_email("hotel@acme.example", call_id: "c1")
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/12}).to_return(body: { status: "waiting", entries: [], more: false }.to_json)
    @conversation.messages.create!(entry_key: "1", entry_id: 1, role: "assistant", content: "",
      tool_calls: [ { "id" => invocation.call_id, "name" => "send_email" } ])

    [ conversation_page_path(@conversation), approval_path(invocation) ].each do |path|
      get path
      assert_equal [ "Yes, this once", "Always, for Jane", "Always, with hotel@acme.example", "No" ],
        css_select(".approval .ui-card__actions button").map { it.text.strip }, path
    end

    post conversation_invocation_approval_path(@conversation, invocation), params: { decision: "approve", always: "agent" }
    assert_equal [ [ "send_email", "" ] ], @agent.permissions.pluck(:tool_name, :recipient)
  end

  test "her card's Always with names the people as her list does: a number as (416) 555-0199, each address of an email" do
    install_voipms_settings
    @agent.update_column(:phone_number, "6475550123") # her number from the pool, as self-serve gives one
    member_contact!(@agent.workspace, "4165550199")
    text = @conversation.invocations.create!(task_id: "7", call_id: "t1", tool_name: "send_text", arguments: { "to" => "4165550199", "body" => "On my way." },
      digest: "t1", state: "awaiting_person", expires_at: 1.hour.from_now)
    get approval_path(text)
    assert_select ".approval .ui-card__actions button", text: "Always, with (416) 555-0199"
    assert_select ".approval .ui-card__actions button", text: /4165550199/, count: 0

    @agent.user.update!(username: "owner")
    email = send_email("robin@example.com", call_id: "e1", cc: "casey@example.com")
    get approval_path(email)
    assert_select ".approval .ui-card__actions button", text: "Always, with robin@example.com and casey@example.com"
  ensure
    remove_voipms_settings
  end

  test "a rule of any other kind says Something else, always: no name of ours, whatever the kind" do
    [ [ "forget_note", "" ], [ "add_routine", "" ], [ "telegram_send", "Telegram chat -1001234567890" ],
      [ "mcp__google__create_event", "" ], [ "use_tool", "" ], [ "send_email", "robin@example.com" ] ]
      .each { |tool, recipient| @agent.permissions.create!(tool_name: tool, recipient: recipient, granted_by: @agent.user) }

    get agent_permissions_path(@agent)

    rules = css_select("#permissions li .ui-row__label").map { it.children.first.text.squish }
    assert_equal [ "Something else, always" ] * 5 + [ "Email robin@example.com" ], rules.sort_by { it.start_with?("Email") ? 1 : 0 }
    page = css_select("#permissions").text
    @agent.permissions.each do |permission|
      [ permission.tool_name, permission.tool_name.humanize, permission.tool_name.tr("_", " ") ].each do |name|
        assert_no_match(/#{Regexp.escape(name)}/i, page, name)
      end
    end
    assert_no_match(/\b(agents?|tools?|telegram|google|routine)\b/i, page)
  end

  test "Ask me first on one person while Email anyone or Text anyone is on says she still won’t ask" do
    @agent.permissions.create!(tool_name: "send_email", granted_by: @agent.user)
    @agent.permissions.create!(tool_name: "send_text", granted_by: @agent.user)
    robin = @agent.permissions.create!(tool_name: "send_email", recipient: "robin@example.com", granted_by: @agent.user)
    number = @agent.permissions.create!(tool_name: "send_text", recipient: "4165550199", granted_by: @agent.user)

    delete agent_permission_path(@agent, robin)
    assert_equal "Done. “Email anyone” is still on, so Jane still won’t ask before emailing robin@example.com.", flash[:notice]
    delete agent_permission_path(@agent, number)
    assert_equal "Done. “Text anyone” is still on, so Jane still won’t ask before texting (416) 555-0199.", flash[:notice]
    delete agent_permission_path(@agent, @agent.permissions.find_by!(tool_name: "send_email"))
    assert_equal "Done. Jane will ask you first next time.", flash[:notice]
  end

  # Jane never asks before texting a member's confirmed cell (Tool::SendText#asks), nor before a reply to a member's
  # email that goes only to them (Conversation#member_reply?): Ask me first on one of theirs says so, in the approved words.
  test "Ask me first on someone in her office says what she still won’t ask about, for her or for another member" do
    ApprovalPhone.create!(user: @agent.user, agent: @agent, number: "4165550123", confirmed_at: Time.current)
    sam = create_user(name: "Sam Rivera", email: "sam@example.com")
    @agent.workspace.memberships.create!(user: sam, role: "member")
    ApprovalPhone.create!(user: sam, agent: @agent, number: "4165550124", confirmed_at: Time.current)
    rules = { [ "send_text", "4165550123" ] => :owner, [ "send_email", @agent.user.email ] => :owner,
      [ "send_text", "4165550124" ] => :member, [ "send_email", "sam@example.com" ] => :member }
      .transform_keys { |(tool, recipient)| @agent.permissions.create!(tool_name: tool, recipient: recipient, granted_by: @agent.user) }
    other = @agent.permissions.create!(tool_name: "send_text", recipient: "6045550111", granted_by: @agent.user)

    rules.each do |rule, whose|
      delete agent_permission_path(@agent, rule)
      assert_equal({ owner: "Done. Jane still won’t ask before texting your confirmed cell, or before answering an email you sent her " \
        "when the answer goes only to you.", member: "Done. Jane still won’t ask before texting Sam Rivera’s confirmed cell, or before " \
        "answering an email they sent her when the answer goes only to them." }.fetch(whose), flash[:notice], rule.recipient)
    end
    delete agent_permission_path(@agent, other)
    assert_equal "Done. Jane will ask you first next time.", flash[:notice]
    assert_empty @agent.permissions.reload
  end

  # A reply to a member's last text from their workspace number goes unasked (Conversation#member_reply?), so
  # "will ask you first" would be untrue; the copy has no words for it yet, so it says nothing.
  test "Ask me first on a member's unconfirmed workspace number says nothing it can't keep" do
    @agent.workspace.memberships.find_by!(user: @agent.user).update!(phone_number: "4165550199")
    number = @agent.permissions.create!(tool_name: "send_text", recipient: "4165550199", granted_by: @agent.user)

    delete agent_permission_path(@agent, number)
    assert_nil flash[:notice]
    assert_empty @agent.permissions.reload
  end

  # The page note: what she never asks about, with or without an Always. For one person, theirs alone.
  test "her list says she never asks before texting her confirmed cell or replying to her alone, when she is the only one" do
    note = "She doesn’t ask before texting your confirmed cell, replying to an email you sent her when it goes only to you, or emailing you alone when you asked her to. Payments always ask. Sign-ins ask too, unless you chose “Always allow” for that site."
    assert_equal 1, @agent.workspace.memberships.count
    get agent_permissions_path(@agent)
    assert_select "#permissions .ui-group__help", text: note
    @agent.permissions.create!(tool_name: "send_text", granted_by: @agent.user)
    get agent_permissions_path(@agent)
    assert_select "#permissions .ui-group__help", text: note
  end

  test "her list says she never asks before texting a confirmed cell in her office or replying to one of them alone" do
    note = "She doesn’t ask before texting a confirmed cell in your office, replying to an email someone in your " \
      "office sent her when it goes only to them, or emailing you alone when you asked her to. Payments always ask. Sign-ins ask too, unless you chose “Always allow” for that site."
    @agent.workspace.memberships.create!(user: create_user(name: "Sam Rivera", email: "sam@example.com"), role: "member")
    get agent_permissions_path(@agent)
    assert_select "#permissions .ui-group__help", text: note
    @agent.permissions.create!(tool_name: "send_text", granted_by: @agent.user)
    get agent_permissions_path(@agent)
    assert_select "#permissions .ui-group__help", text: note
  end

  test "her list omits the owner-only emailing clause when another office member views it" do
    sam = create_user(name: "Sam Rivera", email: "sam@example.com")
    @agent.workspace.memberships.create!(user: sam, role: "member")
    note = "She doesn’t ask before texting a confirmed cell in your office, or replying to an email someone in your " \
      "office sent her when it goes only to them. Payments always ask. Sign-ins ask too, unless someone chose “Always allow” for that site."

    with_setting(:access, :emails, [ sam.email ]) do
      sign_in_via_ajent(subject: sam.oidc_sub, email: sam.email, name: sam.name)
      get agent_permissions_path(@agent)
    end

    assert_response :success
    assert_select "#permissions .ui-group__help", text: note
  end

  test "another self-serve owner's rules are not found, to see or to undo" do
    theirs = create_user(name: "Mallory").agents.sole
    theirs.workspace.update!(self_serve: true)
    permission = theirs.permissions.create!(tool_name: "send_email", granted_by: theirs.user)

    get agent_permissions_path(theirs)
    assert_response :not_found
    delete agent_permission_path(theirs, permission)
    assert_response :not_found
    assert Permission.exists?(permission.id) # tenancy-ok: the test checks the record survived
  end

  private
    def send_email(to, call_id:, cc: nil)
      arguments = { "to" => [ to ], "cc" => [ cc ].compact.presence, "subject" => "Friday", "body" => "Two nights." }.compact
      payload = invocation_payload(@conversation, tool: "send_email", arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: "send_email", arguments: arguments, digest: payload[:digest])
      @conversation.invocations.find_by!(call_id: call_id)
    end
end
