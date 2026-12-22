require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"

# "Ask before email that leaves the team": an agent's
# switch, off by default. On, an email with any recipient who isn't a member of
# the agent's workspace (Workspace#member_contact?) gets a card, even where the
# install approves everything or the owner holds a blanket Always. Only an
# Always for each outside recipient skips it, and "Ask before every email" wins.
class ExternalEmailApprovalsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include EmailTestHelper

  OUTSIDE = "robin@example.com"
  OTHER = "hotel@example.net"

  setup do
    install_sidecar_settings
    install_email_settings
    sign_in_via_ajent
    @agent = User.find_by!(oidc_sub: "42").agents.sole # tenancy-ok: the signed-in person's agent
    @member = @agent.user.email.downcase
    @conversation = create_conversation(@agent)
    @next_call = 0
  end

  teardown do
    remove_email_settings
    remove_sidecar_settings
  end

  test "the switch is off by default, and off, an outside email asks no more than before" do
    assert_not @agent.asks_external_email?
    with_setting(:app, :approvals, "everything") do
      assert allowed?(to: [ OUTSIDE ])
    end
  end

  test "the Permissions page shows the switch off, and it saves for this agent alone" do
    other = @agent.user.personal_workspace.agents.create!(user: @agent.user, name: "Helper", instructions: "Help.", model: @agent.model)
    get agent_permissions_path(@agent)
    assert_select "input#agent_asks_external_email[role=switch]:not([checked])", 1
    assert_select "label[for=agent_asks_external_email]", /Ask before email that leaves the team/

    patch agent_path(@agent), params: { agent: { asks_external_email: "1" } }, headers: { "HTTP_REFERER" => agent_permissions_url(@agent) }
    assert_redirected_to agent_permissions_path(@agent)
    assert @agent.reload.asks_external_email?
    assert_not other.reload.asks_external_email?
    get agent_permissions_path(@agent)
    assert_select "input#agent_asks_external_email[checked]", 1
  end

  test "on, an email only to the team goes as the policy says, and any outside recipient asks, even approving everything" do
    @agent.update!(asks_external_email: true)
    with_setting(:app, :approvals, "everything") do
      assert allowed?(to: [ @member ]), "the team alone: no card"

      [ { to: [ OUTSIDE ] }, { to: [ @member ], cc: [ OUTSIDE ] }, { to: [ @member ], bcc: [ OUTSIDE ] } ].each do |recipients|
        invocation = receive_email(**recipients)
        assert invocation.awaiting_person?, recipients.inspect
        assert_equal [ "recipient" ], invocation.always_choices, "only an Always for the exact recipients is offered"
        assert_match "set to ask before email that leaves the team", invocation.approval_note
      end
    end
  end

  test "on, only an Always for each outside recipient skips the card; a blanket Always or one for someone else doesn't" do
    @agent.update!(asks_external_email: true)
    with_setting(:app, :approvals, "everything") do
      @agent.permissions.create!(tool_name: "send_email", granted_by: @agent.user)
      assert receive_email(to: [ OUTSIDE ]).awaiting_person?, "a blanket Always"

      @agent.permissions.create!(tool_name: "send_email", granted_by: @agent.user, recipient: OTHER)
      assert receive_email(to: [ OUTSIDE ]).awaiting_person?, "an Always for someone else"

      @agent.permissions.create!(tool_name: "send_email", granted_by: @agent.user, recipient: OUTSIDE)
      assert allowed?(to: [ OUTSIDE ]), "an Always for that recipient"
      assert receive_email(to: [ OUTSIDE ], cc: [ "new@example.org" ]).awaiting_person?, "one more outside recipient"
    end
  end

  test "on, a team member beside an outside recipient with an Always needs no Always of their own where the install approves everything" do
    @agent.update!(asks_external_email: true)
    @agent.permissions.create!(tool_name: "send_email", granted_by: @agent.user, recipient: OUTSIDE)

    with_setting(:app, :approvals, "everything") do
      assert allowed?(to: [ @member ], cc: [ OUTSIDE ])
    end
  end

  test "on, a team member beside an outside recipient with an Always still asks under ask, as it does with the switch off" do
    @agent.permissions.create!(tool_name: "send_email", granted_by: @agent.user, recipient: OUTSIDE)
    assert_equal "ask", @agent.workspace.approvals.name

    [ false, true ].each do |on|
      @agent.update!(asks_external_email: on)
      assert_not allowed?(to: [ @member ], cc: [ OUTSIDE ]), "switch #{on ? "on" : "off"}: the member has no Always"
    end
  end

  test "on, in a self-serve workspace the owner's own ask doesn't send to an outside recipient unasked" do
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/\d+/submissions}).to_return(status: 202, body: { id: 1, status: "placed" }.to_json)
    @agent.workspace.update!(self_serve: true)
    @conversation.submit("Email Robin about Friday", request_id: "app-1", author: @agent.user, typed: true)

    assert allowed?(to: [ OUTSIDE ]), "off, her own ask sends it unasked, as before"
    @agent.update!(asks_external_email: true)
    assert_not allowed?(to: [ OUTSIDE ]), "on, it asks though she asked"
  end

  test "Ask before every email still wins over an Always for an outside recipient" do
    @agent.update!(asks_external_email: true, asks_every_email: true)
    @agent.permissions.create!(tool_name: "send_email", granted_by: @agent.user, recipient: OUTSIDE)

    invocation = receive_email(to: [ OUTSIDE ])
    assert invocation.awaiting_person?
    assert_empty invocation.always_choices
  end

  private
    # Whether the call runs without a card: it doesn't ask, or the agent allows it.
    def allowed?(**recipients)
      tool = Tool::SendEmail.new(@conversation.reload.invocations.build(tool_name: "send_email", arguments: email(**recipients)))
      tool.asks.nil? || @agent.reload.allows?(tool)
    end

    def email(to:, cc: nil, bcc: nil) = { "to" => to, "cc" => cc, "bcc" => bcc, "subject" => "Friday #{@next_call}", "body" => "Two nights." }.compact

    def receive_email(**recipients)
      @next_call += 1
      arguments = email(**recipients)
      @conversation.reload
      payload = invocation_payload(@conversation, tool: "send_email", arguments: arguments, call_id: "email_#{@next_call}")
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: payload[:callId], tool: "send_email", arguments: arguments, digest: payload[:digest])
      @conversation.invocations.find_by!(call_id: payload[:callId])
    end
end
