require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# Someone who signed up since APP__NEW_RECIPIENTS_ASK_SINCE is asked before the
# first email or text to anyone new, even one they asked for in chat. Only a
# person's yes makes someone known: not their writing first, nor an earlier send
# nobody was asked about. Everyone from before, and an install with no such
# time, sends as ever (Workspace::NewRecipients). Names and numbers are made up.
class NewRecipientCardTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, EmailTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  OWNER = "mara.quill@example.com"
  ROBIN = "robin@example.net"
  SAM = "sam@example.org"
  ROBINS_CELL = "4165550199"

  setup do
    install_sidecar_settings
    install_email_settings
    install_voipms_settings
    @texts = stub_voipms
    placed = 0
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/\d+/submissions}).to_return { { status: 202, body: { id: placed += 1, status: "placed" }.to_json } }
    @settings = Rails.application.config.x.app
    @since, @settings[:new_recipients_ask_since] = @settings[:new_recipients_ask_since], 1.hour.ago.iso8601
    sign_in_via_ajent(subject: "sub-mara", email: OWNER, name: "Mara Quill", ordinary: false)
    @owner = User.find_by!(oidc_sub: "sub-mara") # tenancy-ok: the person the test signed up
    @owner.update!(username: "mara")
    @agent = @owner.starter
    @agent.update_column(:phone_number, "6475550123") # as the install's pool gives one
    @conversation = create_conversation(@agent)
    ActionMailer::Base.deliveries.clear
    @calls = 0
  end

  teardown do
    @settings[:new_recipients_ask_since] = @since
    remove_voipms_settings
    remove_email_settings
    remove_sidecar_settings
    OmniAuth.config.mock_auth[:ajent] = nil
  end

  test "an address she names in chat gets a card, nothing goes before her yes, and after it the next email goes at once" do
    she_says "Email Robin at #{ROBIN} that Friday works"

    first = email(to: [ ROBIN ])
    assert first.awaiting_person?
    assert_empty sent

    allow first
    assert_equal [ [ ROBIN ] ], sent

    assert_not email(to: [ ROBIN ]).awaiting_person?, "she said yes to Robin once"
    assert_equal [ [ ROBIN ], [ ROBIN ] ], sent
  end

  test "an address that came in an email is still new, though its owner wrote first" do
    @conversation.receive("Can you send the quote?", from: ROBIN, via: "Email", request_id: "email:#{@agent.id}:q1@example.net")
    she_says "Send Robin the quote"

    assert email(to: [ ROBIN ], in_reply_to: "q1@example.net").awaiting_person?
    assert_empty sent
  end

  test "an earlier send nobody was asked about makes no one known" do
    she_says "Email Robin"
    without_the_setting { assert_not email(to: [ ROBIN ]).awaiting_person? }
    assert_equal [ [ ROBIN ] ], sent

    assert email(to: [ ROBIN ]).awaiting_person?
  end

  test "one new address is enough for a card, in to, cc or bcc" do
    she_says "Email Robin"
    allow email(to: [ ROBIN ])

    [ { to: [ ROBIN, SAM ] }, { to: [ ROBIN ], cc: [ SAM ] }, { to: [ ROBIN ], bcc: [ SAM ] }, { to: [ OWNER ], bcc: [ SAM ] } ].each do |recipients|
      assert email(**recipients).awaiting_person?, recipients.inspect
    end
    assert_equal 1, sent.size

    allow email(to: [ ROBIN ], cc: [ SAM ])
    assert_not email(to: [ SAM ], bcc: [ "Robin@Example.net" ]).awaiting_person?, "both were on a card she allowed"
  end

  test "her no leaves the address new" do
    she_says "Email Robin"
    email(to: [ ROBIN ]).deny!(by: @owner)

    assert email(to: [ ROBIN ]).awaiting_person?
    assert_empty sent
  end

  test "mail to her own address goes at once" do
    she_says "Email me the plan"

    assert_not email(to: [ OWNER ]).awaiting_person?
    assert_equal [ [ OWNER ] ], sent
  end

  test "a standing permission, for one address or for all email, needs no card" do
    she_says "Email Robin and Sam"
    @agent.permissions.create!(tool_name: "send_email", granted_by: @owner, recipient: ROBIN)
    assert_not email(to: [ ROBIN ]).awaiting_person?
    assert email(to: [ SAM ]).awaiting_person?

    @agent.permissions.create!(tool_name: "send_email", granted_by: @owner)
    assert_not email(to: [ SAM ]).awaiting_person?
  end

  test "a text to someone new gets the card too, though they texted first, and after her yes the next needs none" do
    texted_before(@agent, ROBINS_CELL)
    she_says "Text Robin that Friday works"

    first = text(ROBINS_CELL)
    assert first.awaiting_person?
    assert_empty texts_in(@texts)

    first.approve!(by: @owner, verbal_consent: true)
    assert_not text(ROBINS_CELL).awaiting_person?
  end

  test "a further assistant in her office asks too, and knows whom she has said yes to" do
    second = @owner.start_agent("Ledger")
    she_says "Email Robin"
    allow email(to: [ ROBIN ])

    @conversation = create_conversation(second, durable_id: "13")
    she_says "Email Robin and Sam"
    assert email(to: [ SAM ]).awaiting_person?
    assert_not email(to: [ ROBIN ]).awaiting_person?
  end

  test "someone who signed up before the time sends as before, their new assistants too" do
    @owner.update_columns(created_at: 2.hours.ago)
    texted_before(@agent, ROBINS_CELL)
    she_says "Email and text Robin"

    assert_not email(to: [ ROBIN ]).awaiting_person?
    assert_not text(ROBINS_CELL).awaiting_person?

    @conversation = create_conversation(@owner.start_agent("Ledger"), durable_id: "13")
    she_says "Email Sam"
    assert_not email(to: [ SAM ]).awaiting_person?
  end

  test "an install that sets no time sends as before" do
    texted_before(@agent, ROBINS_CELL)
    she_says "Email and text Robin"

    without_the_setting do
      assert_not email(to: [ ROBIN ]).awaiting_person?
      assert_not text(ROBINS_CELL).awaiting_person?
    end
  end

  test "an office that isn't self-serve sends as before, whenever its owner came" do
    @agent.workspace.update!(self_serve: false)

    with_setting(:app, :approvals, "everything") { assert_not email(to: [ ROBIN ]).awaiting_person? }
  end

  private
    def she_says(words)
      @conversation.submit(words, request_id: "app-#{@calls += 1}", author: @owner, typed: true)
    end

    def email(**arguments)
      call("send_email", { "subject" => "Friday #{@calls += 1}", "body" => "Friday works.", "new_thread" => true }.merge(arguments.stringify_keys))
    end

    def text(number) = call("send_text", { "to" => number, "body" => "Friday works, take #{@calls += 1}." })

    # Her assistant's call as the sidecar makes it, and run if nothing waits on her.
    def call(tool, arguments)
      receive(tool, arguments, "call_#{@calls}")
    end

    # Her yes; the sidecar then asks again, and the call runs.
    def allow(invocation)
      invocation.approve!(by: @owner)
      receive(invocation.tool_name, invocation.arguments, invocation.call_id)
    end

    def receive(tool, arguments, call_id)
      payload = invocation_payload(@conversation.reload, tool:, arguments:, call_id:)
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id:, tool:, arguments:, digest: payload[:digest])
      perform_enqueued_jobs(only: InvocationCallJob)
      @conversation.invocations.find_by!(call_id:)
    end

    def without_the_setting(&) = with_setting(:app, :new_recipients_ask_since, nil, &)

    def sent = ActionMailer::Base.deliveries.map { [ *it.to, *it.cc, *it.bcc ] }
end
