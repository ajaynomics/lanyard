require "test_helper"
require "action_mailbox/test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"
require_relative "../test_helpers/passbolt_test_helper"
require_relative "../test_helpers/email_test_helper"

# Approvals by text: a small approval card is texted, from the agent's own
# number, to the person's confirmed mobile (ApprovalPhone), and answered
# "YES {code}" or "NO". voip.ms's callback says only that a text came, by its
# id; the text itself is read back from voip.ms, so these tests list each
# reply where voip.ms would and send the callback nothing else that counts.
class ApprovalTextsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, VoipmsTestHelper, PassboltTestHelper, EmailTestHelper, ActiveJob::TestHelper, ActionMailbox::TestHelper

  TOKEN = "s" * 40
  MOBILE = "6045550199"
  ASK = /\AAllow Assistant to (.+)\? Reply YES (\d{4}) or NO\.\z/

  setup do
    install_sidecar_settings
    install_voipms_settings
    Rails.application.config.x.voipms.merge!(sms_token: TOKEN)
    sign_in_via_ajent
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the signed-in person
    @agent = @user.agents.sole
    @agent.update!(phone_number: "6475550123", asks_every_text: true)
    @conversation = create_conversation(@agent)
    ApprovalPhone.create!(user: @user, agent: @agent, number: MOBILE, confirmed_at: Time.current)
    @calls = 0
    @received = []
    @forms = stub_voipms do |form|
      if form["method"] == "getSMS"
        listed = @received.select { it["id"] == form["sms"] }
        listed.any? ? { status: "success", sms: listed } : { status: "no_sms" }
      else
        { status: "success", sms: 23434 + @forms.size }
      end
    end
  end

  teardown do
    remove_voipms_settings
    remove_sidecar_settings
  end

  test "a small approval card is texted from the agent's number to the confirmed mobile: name and title, never the words" do
    invocation = ask_to_text("Your parcel is here.")

    assert invocation.awaiting_person?
    text = texts_to_person.sole
    assert_match ASK, text
    assert_no_match(/parcel/, text, "the call's arguments never go in the text")
    assert_equal [ "6475550123" ], @forms.select { it["method"] == "sendSMS" && it["dst"] == MOBILE }.map { it["did"] }.uniq
    approval_text = ApprovalText.sole
    assert_equal [ invocation, @user, @agent ], [ approval_text.invocation, approval_text.user, approval_text.agent ]
    assert_equal Invocation::Card.new(invocation).version, approval_text.version
    assert_operator approval_text.expires_at, :<=, invocation.expires_at
    refute_includes (enqueued_jobs + performed_jobs).inspect, MOBILE, "the queue holds no number"
  end

  # Only a card that needs the screen links to it (Tool.on_screen?): a saved
  # sign-in is filled in the agent's browser, which the person may want to watch.
  test "a card that needs the screen links to it, once, for ten minutes, while it can be shared, in a text after the ask; no other text does" do
    @agent.create_computer!(provider: "sprites", state: "on")
    install_fake_passbolt
    invocation = ask_to_sign_in

    assert_equal 2, sent_to_person.size, "the ask, then the link: each arrives whole as one text"
    first, second = sent_to_person
    ask = second
    assert_match ASK, first
    link = second.to_s[%r{\ASee Assistant's screen live for 10 minutes: (http\S+/screen_passes/[A-Za-z0-9]+)\z}, 1]
    assert link, ask
    token = link.split("/").last
    pass = ScreenPass.find_by_token(token)
    assert_equal [ @conversation, @user ], [ pass.conversation, pass.created_by ]
    assert_operator pass.expires_at, :<=, ScreenPass::LASTS.from_now
    assert_equal 1, ScreenPass.count
    assert_not_includes pass.attributes.to_json, token, "the pass keeps no token"
    refute_includes (enqueued_jobs + performed_jobs).inspect, token, "the queue holds no token"

    code = first[ASK, 2]
    reply "yes 0000" unless code == "0000"
    reply "yes maybe"
    reply "no"
    assert invocation.reload.denied?
    replies = sent_to_person.drop(2) # the ask, and the link
    assert_equal 3, replies.size
    assert replies.none? { it.include?("screen_passes") || it.include?("screen live") }, replies.inspect
    assert_equal 1, ScreenPass.count, "only the ask issues a link"
  ensure
    remove_fake_passbolt
  end

  test "a card that doesn't need the screen gets no link, even while the screen can be shared" do
    @agent.create_computer!(provider: "sprites", state: "on")
    assert @conversation.shareable_screen?

    assert_no_difference -> { ScreenPass.count } do
      ask_to_text
    end
    assert_match ASK, sent_to_person.sole
  end

  test "without a screen to share, the ask is the ask alone, and no link is made" do
    assert_no_difference -> { ScreenPass.count } do
      ask_to_text
    end
    assert_match ASK, sent_to_person.sole
  end

  # Two parts sent a second apart reached a phone out of order (Voipms::PART_GAP):
  # a part with the code must never come alone.
  test "every text with a code, or that asks for a yes, is one text within one SMS, however long the names" do
    @agent.update!(name: ([ "Robin" ] * 30).join(" "))
    invocation = ask_to_text
    ask = sent_to_person.sole
    assert_match(/\AAllow Robin .*\? Reply YES \d{4} or NO\.\z/, ask)
    right = ask[/YES (\d{4})/, 1]
    reply "yes #{right == "0000" ? "0001" : "0000"}"
    reply "yes please"

    sends = @forms.select { it["method"].in?(%w[ sendSMS sendMMS ]) && it["dst"] == MOBILE }
    assert_equal 3, sends.size, sends.map { it["message"] }.inspect
    sends.each do |form|
      assert_equal "sendSMS", form["method"]
      assert_operator form["message"].length, :<=, DurableAssistants::Voipms::SMS_LIMIT, form["message"]
      assert_match(/Reply YES #{right} /, form["message"])
    end
    assert invocation.reload.awaiting_person?
  end

  test "no confirmed mobile, no text" do
    @user.approval_phone.update!(confirmed_at: nil)
    ask_to_text

    assert_empty texts_to_person
    assert_empty ApprovalText.all
  end

  test "a mobile that texted STOP to her number gets no approval text; the card waits on the web" do
    @agent.stop_texts(MOBILE)
    invocation = ask_to_text

    assert_empty texts_to_person
    assert invocation.reload.awaiting_person?
  end

  test "YES with the code allows the card, and says so" do
    invocation = ask_to_text
    reply "yes #{code}"

    assert invocation.reload.approved?
    assert_equal @user, invocation.approval.decided_by
    assert_equal "Got it. Assistant is going ahead.", texts_to_person.last
  end

  test "a cell another person, in another workspace, confirmed first: YES with the code through her own assistant still allows her card" do
    kim = create_user(name: "Kim")
    @user.approval_phone.destroy!
    ApprovalPhone.create!(user: kim, agent: kim.agents.sole, number: MOBILE, confirmed_at: Time.current)
    ApprovalPhone.create!(user: @user, agent: @agent, number: MOBILE, confirmed_at: Time.current)
    invocation = ask_to_text
    reply "yes #{code}"

    assert invocation.reload.approved?
    assert_equal @user, invocation.approval.decided_by
  end

  test "a shared cell's yes approves nothing: two members of one workspace on one cell, and neither is the one who answered" do
    sam = create_user(name: "Sam").tap { @agent.workspace.memberships.create!(user: it, role: "member") }
    ApprovalPhone.create!(user: sam, agent: @agent, number: MOBILE, confirmed_at: Time.current)
    invocation = ask_to_text
    reply "yes #{code}"

    assert invocation.reload.awaiting_person?
    assert_nil invocation.approval
  end

  test "NO, with no code, declines it" do
    invocation = ask_to_text
    reply "No thanks"

    assert invocation.reload.denied?
    assert_equal "OK, Assistant won't go ahead.", texts_to_person.last
  end

  test "a reply that would run past one SMS with her name says she instead, never cut" do
    @agent.name = "A" * 140
    replies = %w[ yes no expired ].index_with { ApprovalText.new(agent: @agent).body(it) }

    assert_equal({ "yes" => "Got it. She's going ahead.", "no" => "OK, #{"A" * 140} won't go ahead.", "expired" => "That ask expired, so she didn't go ahead." },
      replies, "NO with 140 is exactly 160, so it keeps the name")
    @agent.name = "A" * 141
    assert_equal "OK, she won't go ahead.", ApprovalText.new(agent: @agent).body("no")
    @agent.name = "A" * 20
    replies = %w[ yes no expired ].map { ApprovalText.new(agent: @agent).body(it) }
    assert_equal [ "Got it. #{"A" * 20} is going ahead.", "OK, #{"A" * 20} won't go ahead.", "That ask expired, so #{"A" * 20} didn't go ahead." ], replies
    replies.each { assert_operator it.length, :<=, DurableAssistants::Voipms::SMS_LIMIT }
  end

  test "three wrong codes end the ask; the right one after allows nothing" do
    invocation = ask_to_text
    right = code
    wrong = format("%04d", (right.to_i + 1) % 10_000)

    reply "YES #{wrong}"
    assert_equal "That code doesn't match. Reply YES #{right} to allow it, or NO.", texts_to_person.last
    reply "YES #{wrong}"
    reply "YES #{wrong}"
    assert_equal "That ask expired, so Assistant didn't go ahead.", texts_to_person.last
    sent = texts_to_person.size
    reply "YES #{right}"

    assert invocation.reload.awaiting_person?, "the card stays on the web"
    assert_equal sent, texts_to_person.size, "an ask that is over says so once"
    assert_equal "That ask expired, so Assistant didn't go ahead.", texts_to_person.last
  end

  test "a card that changed since it was texted isn't allowed from the text" do
    invocation = ask_to_text
    ApprovalText.sole.update_column(:version, "a card as it was before")
    reply "YES #{code}"

    assert invocation.reload.awaiting_person?
    assert_match(/\AThat ask expired/, texts_to_person.last)
  end

  test "a text after thirty minutes, or after the card's own expiry, allows nothing" do
    invocation = ask_to_text
    travel ApprovalText::LASTS + 1.second
    reply "YES #{code}"

    assert invocation.reload.awaiting_person?
    assert_match(/\AThat ask expired/, texts_to_person.last)
  end

  test "only the person's confirmed mobile answers: another number, or a confirmed one of someone outside the workspace, does nothing" do
    invocation = ask_to_text
    outsider = create_user(name: "Mallory")
    ApprovalPhone.create!(user: outsider, agent: outsider.agents.sole, number: "6045550111", confirmed_at: Time.current)
    sent = texts_to_person.size

    reply "YES #{code}", from: "6045550111"
    reply "YES #{code}", from: "2125550100"
    reply "YES #{code}", to: "4165550000"

    assert invocation.reload.awaiting_person?
    assert_equal sent, texts_to_person.size, "nothing texted back"
    assert_empty @forms.select { it["method"] == "sendSMS" && it["dst"].in?(%w[ 6045550111 2125550100 ]) }
  end

  # Anyone holding the callback's token could write its words, so only what
  # voip.ms lists for the text's id answers an approval.
  test "a callback's words never answer an approval: only what voip.ms lists for its id" do
    invocation = ask_to_text
    @received << listing(9001, "NO")
    perform_enqueued_jobs(only: [ ApprovalTextReplyJob, ApprovalTextJob ]) do
      get text_webhook_path(TOKEN, id: 9001, message: "YES #{code}", from: MOBILE, to: @agent.phone_number)
    end

    assert_response :success
    assert invocation.reload.denied?
    assert_equal [ "9001" ], @forms.select { it["method"] == "getSMS" }.map { it["sms"] }
  end

  test "a callback's YES answers nothing when voip.ms can't give the text back" do
    invocation = ask_to_text
    yes = "YES #{code}"
    [ -> { raise Net::ReadTimeout }, -> { { status: "invalid_credentials" } }, -> { { status: "no_sms" } } ].each_with_index do |fails, i|
      stub_voipms { it["method"] == "getSMS" ? fails.call : { status: "success", sms: 1 } }
      perform_enqueued_jobs(only: [ ApprovalTextReplyJob, ApprovalTextJob ]) do
        get text_webhook_path(TOKEN, id: 9100 + i, message: yes, from: MOBILE, to: @agent.phone_number)
      end
    end

    assert invocation.reload.awaiting_person?
  end

  test "an id voip.ms doesn't list does nothing" do
    invocation = ask_to_text
    perform_enqueued_jobs(only: [ ApprovalTextReplyJob, ApprovalTextJob ]) { get text_webhook_path(TOKEN, id: 424242, message: "YES #{code}") }

    assert invocation.reload.awaiting_person?
    assert_equal 1, texts_to_person.size
  end

  test "each reply is read once: its callback again, or an older id, does nothing" do
    invocation = ask_to_text
    right = code
    wrong = format("%04d", (right.to_i + 1) % 10_000)

    reply "YES #{wrong}", id: 500
    2.times { perform_enqueued_jobs(only: [ ApprovalTextReplyJob, ApprovalTextJob ]) { get text_webhook_path(TOKEN, id: 500) } }
    assert_equal 1, ApprovalText.sole.attempts
    assert_no_enqueued_jobs only: TextReceiveJob # an answer, read again, never reaches the agent's thread

    @received << listing(499, "YES #{right}")
    perform_enqueued_jobs(only: [ ApprovalTextReplyJob, ApprovalTextJob ]) { get text_webhook_path(TOKEN, id: 499) }
    assert invocation.reload.awaiting_person?
    assert_no_enqueued_jobs only: TextReceiveJob # an older yes, with its live code, never reaches the agent's thread
  end

  test "a text sent before the ask is not its answer" do
    invocation = ask_to_text
    reply "YES #{code}", at: 10.minutes.ago

    assert invocation.reload.awaiting_person?
  end

  test "while an ask is live, other words reach the agent's thread with no reply; a card answered on the web gets no reply to a later text" do
    invocation = ask_to_text
    asked = texts_to_person.size
    reply "what is this?", id: 800
    assert_equal asked, texts_to_person.size, "no \"didn't catch that\": it isn't an answer"
    assert_enqueued_with job: TextReceiveJob, args: [ "800" ]
    assert_equal 0, ApprovalText.sole.attempts, "and not a try"

    reply "yes please"
    assert_equal "Sorry, I didn't catch that. Reply YES #{code} to allow it, or NO.", texts_to_person.last

    invocation.deny!(by: @user)
    sent = texts_to_person.size
    reply "YES #{code}"
    reply "Thanks, see you Friday"

    assert invocation.reload.denied?
    assert_equal sent, texts_to_person.size
  end

  test "a card whose tool has since been turned off can't be allowed from the text, as on the web" do
    invocation = ask_to_text
    @agent.update!(disabled_tools: [ "send_text" ])
    refute_equal :approval, invocation.reload.asks, "the card no longer asks for an approval"

    reply "YES #{code}"

    assert invocation.reload.awaiting_person?, "the card stays on the web until it expires"
    assert_match(/\AThat ask expired/, texts_to_person.last)
  end

  test "texts that seem to come from the person can't make the install text them without end" do
    invocation = ask_to_text
    5.times { |n| reply "yes, what is #{n}?" }
    assert_equal [ "Sorry", "Sorry", "That ask expired" ],
      texts_to_person.drop(1).map { it[/\A(Sorry|That ask expired)/] }, "two replies, then expired once, then nothing"
    assert invocation.reload.awaiting_person?

    later = ask_to_text
    later_code = texts_to_person.last[ASK, 2]
    travel ApprovalText::LASTS + 1.second
    sent = texts_to_person.size
    3.times { reply "YES #{later_code}" }
    3.times { reply "NO" }
    assert_equal 1, texts_to_person.size - sent, "an ask that is over says expired once"
    assert later.reload.awaiting_person?
  end

  # A live replay (invocation 45): the owner texted Jane while her send_email
  # card waited, words that answer nothing. The text is Jane's to answer, by
  # text, once; the card stays open, neither allowed, sent nor dropped, and
  # the sidecar's hand-back (Invocation#hands_back?) leaves it so.
  test "the owner's text while a send_email card waits is answered once by text, and leaves the card open" do
    install_email_settings
    @agent.update!(asks_every_text: false)
    told = stub_thread
    arguments = { "to" => [ @user.email ], "subject" => "Plans", "body" => "Here they are." }
    card = perform_enqueued_jobs(only: ApprovalTextJob) { call("send_email", arguments, call_id: "c45") }
    assert card.awaiting_person?
    assert_equal 1, texts_to_person.size, "the ask"
    before = card.reload.attributes.slice(*%w[ state asked expires_at preview approver_id handed_back_at ])

    reply "Are you still there?", id: 900
    perform_enqueued_jobs(only: TextReceiveJob)
    assert_match "[Text from #{@user.name}.", told.sole["content"]
    assert_equal({ "via" => "Text", "to" => MOBILE, "read_back" => true }, @conversation.submissions.find_by!(request_id: "text:#{@agent.id}:900").answer_back)

    # A message is waiting, so the sidecar hands the card back and the agent carries on.
    assert_equal "handedBack", call("send_email", arguments, call_id: "c45", hand_back: true, outcome: true)["status"]
    assert_equal "send_text", call("send_text", { "to" => MOBILE, "body" => "Yes, here." }, call_id: "c46").tap {
      assert_not it.awaiting_person?, "her owner-only reply raises no card"
      perform_enqueued_jobs(only: InvocationCallJob)
    }.tool_name
    run_ends("text:#{@agent.id}:900", "Yes, here.")

    # Then she mails Jane, and Jane answers in its thread while the card still waits.
    receive_inbound_email_from_mail(from: @user.email, to: @agent.email_address, subject: "Re-walk test 2", body: "And by mail?", message_id: "walk2@example.com")
    mailed = { "to" => [ @user.email ], "subject" => "Re: Re-walk test 2", "body" => "Here too.", "in_reply_to" => "walk2@example.com" }
    assert_not call("send_email", mailed, call_id: "c47").awaiting_person?, "her owner-only reply in the thread raises no card"
    perform_enqueued_jobs(only: InvocationCallJob)
    assert_equal [ "walk2@example.com" ], ActionMailer::Base.deliveries.map(&:in_reply_to)

    assert_equal [ "Yes, here." ], texts_to_person.drop(1), "answered once, by text"
    card.reload
    assert_equal before.except("handed_back_at"), card.attributes.slice(*before.keys).except("handed_back_at")
    assert card.awaiting_person?
    assert_nil card.approval
    assert_equal [ "Here too." ], ActionMailer::Base.deliveries.map { it.text_part.decoded }, "the card's mail never went"
    assert_nil ApprovalText.sole.answered_at
    assert_equal 0, ApprovalText.sole.attempts
  ensure
    remove_email_settings
  end

  private
    # The agent's call as the sidecar makes it: the invocation, or what Rails answered.
    def call(tool, arguments, call_id:, hand_back: false, outcome: false)
      @conversation.reload
      payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
      answer = Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: tool, arguments: arguments,
        digest: payload[:digest], hand_back: hand_back)
      outcome ? answer.deep_stringify_keys : @conversation.invocations.find_by!(call_id: call_id)
    end

    # The thread in the sidecar: what it was asked to take in.
    def stub_thread
      told = []
      stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/12/submissions\z}).to_return { |request|
        told << JSON.parse(request.body)
        { status: 202, body: { id: told.size, status: "queued" }.to_json } }
      told
    end

    # Her run on it ends with a reply: the thread takes it in, and the last frame settles the run.
    def run_ends(request_id, reply)
      stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [
        { id: "u-#{request_id}", entryId: 1, role: "user", content: "[Text]", requestId: request_id },
        { id: "a-#{request_id}", entryId: 2, role: "assistant", content: reply } ], cursor: nil, more: false }.to_json)
      @conversation.reload.receive_frame(seq: 1, busy: true, tail: reply, failure: nil)
      perform_enqueued_jobs { @conversation.receive_frame(seq: 2, busy: false, tail: "", failure: nil) }
    end

    def ask_to_text(body = "Your parcel is here.")
      @calls += 1
      @conversation.reload
      arguments = { "to" => "4165550199", "body" => body }
      payload = invocation_payload(@conversation, tool: "send_text", arguments: arguments, call_id: "send_#{@calls}")
      perform_enqueued_jobs(only: ApprovalTextJob) do
        Invocation.receive(@conversation, task_id: payload[:taskId], call_id: payload[:callId], tool: "send_text", arguments: arguments, digest: payload[:digest])
      end
      @conversation.invocations.find_by!(call_id: payload[:callId])
    end

    # A text to the agent's number, listed by voip.ms under its id, and the callback that says it came.
    def ask_to_sign_in
      @conversation.reload
      arguments = { "name" => "Bank" }
      payload = invocation_payload(@conversation, tool: "sign_in_with_saved_password", arguments: arguments, call_id: "sign_in_1")
      perform_enqueued_jobs(only: ApprovalTextJob) do
        Invocation.receive(@conversation, task_id: payload[:taskId], call_id: payload[:callId], tool: "sign_in_with_saved_password", arguments: arguments, digest: payload[:digest])
      end
      @conversation.invocations.find_by!(call_id: "sign_in_1")
    end

    def reply(body, from: MOBILE, to: @agent.phone_number, id: 1000 + @received.size, at: Time.current)
      @received << listing(id, body, from:, to:, at:)
      perform_enqueued_jobs(only: [ ApprovalTextReplyJob, ApprovalTextJob ]) { get text_webhook_path(TOKEN, id: id) }
      assert_equal "ok", response.body
    end

    def listing(id, body, from: MOBILE, to: @agent.phone_number, at: Time.current)
      { "id" => id.to_s, "date" => at.utc.strftime("%Y-%m-%d %H:%M:%S"), "type" => "1", "did" => to, "contact" => from, "message" => body }
    end

    def texts_to_person = texts_in(@forms.select { it["dst"] == MOBILE })

    def code = texts_to_person.first[ASK, 2]

    # Every text to the person, a long one sent in parts (Voipms.send_text).
    def sent_to_person = texts_in(@forms.select { it["dst"] == MOBILE })
end
