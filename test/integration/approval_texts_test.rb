require "test_helper"
require "ed25519"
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
  # Opened by the install's name (ApprovalText#asking).
  ASK = /\A#{Regexp.escape(DurableAssistants.config(:app, :name))}: Allow Assistant to (.+)\? Reply YES (\d{4}) or NO\.\z/

  setup do
    install_sidecar_settings
    install_voipms_settings
    Rails.application.config.x.voipms.merge!(sms_token: TOKEN)
    sign_in_via_ajent
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the signed-in person
    @agent = @user.agents.sole
    @agent.update!(phone_number: "6475550123", asks_every_text: true)
    # If I miss something: Then text me (users.when_missed), as ticking the box picks.
    @user.update!(when_missed: "text")
    @conversation = create_conversation(@agent)
    texted_before(@agent, "4165550199")
    ApprovalPhone.create!(user: @user, agent: @agent, number: MOBILE, confirmed_at: Time.current, texts_agreed_at: Time.current)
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

  test "a confirmed mobile that agreed to no texts is texted no card; the card waits in the app" do
    @user.approval_phone.update!(texts_agreed_at: nil)
    invocation = ask_to_text("Your parcel is here.")

    assert invocation.awaiting_person?
    assert_empty texts_to_person
    assert_empty ApprovalText.all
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

  # 10DLC: the ask opens with the install's name, as the account-notification sample filed with the
  # carriers shows it ("Acorn: Allow Robin to send email? Reply YES 1234 or NO."), and the answer it asks for is unchanged.
  test "the ask opens with the install's name, the action whole, and the YES it asks for unchanged" do
    with_setting(:app, :name, "Acorn") { ask_to_text }

    ask = sent_to_person.sole
    assert_match(/\AAcorn: Allow Assistant to [^.]+\? Reply YES \d{4} or NO\.\z/, ask)
    assert_not_includes ask, "...", "the name leaves the action its words"
    reply "YES #{ask[/YES (\d{4})/, 1]}"
    assert_equal "Got it. Assistant is going ahead.", texts_to_person.last
  end

  test "with the longest name an install has and an agent's long name, the ask is still one plain SMS opening with the install's name" do
    @agent.update!(name: ([ "Robin" ] * 30).join(" "))
    with_setting(:app, :name, "Example Shared") { ask_to_text }

    ask = sent_to_person.sole
    assert_match(/\AExample Shared: Allow Robin .+\? Reply YES \d{4} or NO\.\z/, ask)
    assert ask.ascii_only?, "plain GSM-7, 160 to an SMS"
    assert_operator ask.length, :<=, DurableAssistants::Voipms::GSM7_LIMIT
    assert DurableAssistants::Voipms.sms?(ask)
    assert_equal [ "sendSMS" ], @forms.select { it["dst"] == MOBILE }.map { it["method"] }
  end

  # In GSM-7 an action past ACTION_FLOOR that fits is sent whole, not cut at the floor.
  test "an action longer than the floor that fits one GSM-7 SMS goes whole" do
    @agent.update!(name: "Robin Robin Robin Robin")
    with_setting(:app, :name, "Example Shared") { ask_to_text }

    assert_match(/ to send text as Robin Robin Robin Robin\? Reply YES \d{4} or NO\.\z/, sent_to_person.sole)
  end

  # Past GSM-7 an SMS holds 70, and the install's name takes 16 of them: the agent's name gives way
  # before the action does, then she is "her", so the person always reads what she is asked to allow.
  [ "Zoë Assistant Bot", "Robin \u{1F338} Robin Robin", "\u{1F338}" * 16 ].each do |name|
    test "an agent named #{name.inspect}, past GSM-7: the ask is one SMS, opening with the install's name, and shows the action's first words" do
      @agent.update!(name: name)
      with_setting(:app, :name, "Example Shared") { ask_to_text }

      ask = sent_to_person.sole
      assert_match(/\AExample Shared: Allow .+ to send text as .{3,}\? Reply YES \d{4} or NO\.\z/, ask)
      assert DurableAssistants::Voipms.sms?(ask), ask
      assert_equal [ "sendSMS" ], @forms.select { it["dst"] == MOBILE }.map { it["method"] }
    end
  end

  # Two parts sent a second apart reached a phone out of order (Voipms::PART_GAP):
  # a part with the code must never come alone.
  test "every text with a code, or that asks for a yes, is one text within one SMS, however long the names" do
    @agent.update!(name: ([ "Robin" ] * 30).join(" "))
    invocation = ask_to_text
    ask = sent_to_person.sole
    assert_match(/\A#{Regexp.escape(DurableAssistants.config(:app, :name))}: Allow Robin .*\? Reply YES \d{4} or NO\.\z/, ask)
    right = ask[/YES (\d{4})/, 1]
    reply "yes #{right == "0000" ? "0001" : "0000"}"
    reply "yes please"

    sends = @forms.select { it["method"].in?(%w[ sendSMS sendMMS ]) && it["dst"] == MOBILE }
    assert_equal 3, sends.size, sends.map { it["message"] }.inspect
    sends.each do |form|
      assert_equal "sendSMS", form["method"]
      assert DurableAssistants::Voipms.sms?(form["message"]), form["message"]
      assert_match(/Reply YES #{right} /, form["message"])
    end
    assert invocation.reload.awaiting_person?
  end

  # The welcome offers to brief her or wrap up, while a card may be live. Words that
  # don't start with yes or no are hers to say to the agent and spend nothing. A bare
  # yes is ambiguous: most often the card's answer without its code, so it is
  # asked for the code, spends a try, and never reaches the agent (who can't allow
  # the card).
  test "while an approval is live, words for the agent reach it and spend no try; a bare yes is asked for the code" do
    ask_to_text
    reply "all of them", id: 2920
    assert_enqueued_with job: TextReceiveJob, args: [ "2920" ]
    assert_equal 0, ApprovalText.sole.attempts

    reply "yes", id: 2921
    assert_equal "Sorry, I didn't catch that. Reply YES #{code} to allow it, or NO.", texts_to_person.last
    assert_equal 1, ApprovalText.sole.attempts
    assert_not enqueued_jobs.any? { it[:job] == TextReceiveJob && it[:args].first == "2921" }, "never the agent's to read"
  end

  test "a card offered again is not texted again, and keeps its code" do
    invocation = ask_to_text
    right = code

    perform_enqueued_jobs(only: ApprovalTextJob) { ApprovalText.offer(invocation, @user) }
    assert_equal 1, texts_to_person.size
    assert_equal right, ApprovalText.sole.code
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
    ApprovalPhone.create!(user: kim, agent: kim.agents.sole, number: MOBILE, confirmed_at: Time.current, texts_agreed_at: Time.current)
    ApprovalPhone.create!(user: @user, agent: @agent, number: MOBILE, confirmed_at: Time.current, texts_agreed_at: Time.current)
    invocation = ask_to_text
    reply "yes #{code}"

    assert invocation.reload.approved?
    assert_equal @user, invocation.approval.decided_by
  end

  test "a shared cell's yes approves nothing: two members of one workspace on one cell, and neither is the one who answered" do
    sam = create_user(name: "Sam").tap { @agent.workspace.memberships.create!(user: it, role: "member") }
    ApprovalPhone.create!(user: sam, agent: @agent, number: MOBILE, confirmed_at: Time.current, texts_agreed_at: Time.current)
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
    card = ask_to_text
    @agent.name = "A" * 140
    replies = %w[ yes no expired ].index_with { ApprovalText.new(agent: @agent, invocation: card).body(it) }

    assert_equal({ "yes" => "Got it. She's going ahead.", "no" => "OK, #{"A" * 140} won't go ahead.", "expired" => "That ask expired, so she didn't go ahead." },
      replies, "NO with 140 is exactly 160, so it keeps the name")
    @agent.name = "A" * 141
    assert_equal "OK, she won't go ahead.", ApprovalText.new(agent: @agent, invocation: card).body("no")
    @agent.name = "A" * 20
    replies = %w[ yes no expired ].map { ApprovalText.new(agent: @agent, invocation: card).body(it) }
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
    ApprovalPhone.create!(user: outsider, agent: outsider.agents.sole, number: "6045550111", confirmed_at: Time.current, texts_agreed_at: Time.current)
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

  test "one YES with the code is one approval: the text is answered and never reaches the agent's thread" do
    invocation = ask_to_text
    reply "YES #{code}"

    assert_equal 1, Approval.where(invocation: invocation).count
    assert ApprovalText.sole.answered_at, "answered"
    assert_no_enqueued_jobs only: TextReceiveJob
  end

  # The same card allowed on the web a moment before her YES came: her YES answered it too, and is not the agent's to read.
  test "a YES with the code for a card already allowed elsewhere is not a message to the agent, and the text is answered" do
    invocation = ask_to_text
    right = code
    invocation.approve!(by: @user)
    sent = texts_to_person.size

    reply "YES #{right}"

    assert_equal 1, Approval.where(invocation: invocation).count
    assert ApprovalText.sole.answered_at, "answered, either way"
    assert_no_enqueued_jobs only: TextReceiveJob
    assert_equal sent, texts_to_person.size, "nothing more is said to it"
  end

  # Only her YES with the code is the card's; other words, a no among them, are hers to say to her agent.
  test "a no with more to say, to a card already decided, reaches the agent's thread and closes nothing" do
    invocation = ask_to_text
    invocation.approve!(by: @user)
    sent = texts_to_person.size

    reply "No, wait till Monday", id: 900

    assert_enqueued_with job: TextReceiveJob, args: [ "900" ]
    assert_nil ApprovalText.sole.answered_at, "nothing closed"
    assert_equal sent, texts_to_person.size, "and nothing said back to it"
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

  # A question (Tool::AskPerson) is texted whole, its options numbered, and
  # answered by a number, or numbers where several may be chosen, or in words.
  test "a question is texted with its options numbered, and a number answers it once" do
    invocation = ask_person("question" => "Which day suits you?", "options" => %w[ Monday Tuesday ])

    assert_equal "Assistant asks: Which day suits you? 1 Monday, 2 Tuesday. Reply with a number, or in words.", texts_to_person.sole
    assert_equal :question, ApprovalText.sole.kind
    assert_no_match(/YES|\d{4}/, texts_to_person.sole, "a question is texted with no code: its answer allows nothing")
    reply "2"
    assert_equal [ "Tuesday" ], invocation.reload.answer.selections
    assert_equal @user, invocation.answer.decided_by
    assert_equal "Got it. Assistant has your answer.", texts_to_person.last

    sent = texts_to_person.size
    reply "1", id: 2900
    assert_equal [ "Tuesday" ], invocation.reload.answer.selections, "answered once"
    assert_equal sent, texts_to_person.size
    assert_enqueued_with job: TextReceiveJob, args: [ "2900" ]
  end

  test "a question is answered in words, with or without options" do
    open_ended = ask_person("question" => "When should I call?")
    assert_equal "Assistant asks: When should I call? Reply in words.", texts_to_person.last
    reply "After lunch, please"
    assert_equal "After lunch, please", open_ended.reload.answer.text

    offered = ask_person("question" => "Which room?", "options" => [ "Room 2", "Room 5" ])
    reply "neither, the big one"
    assert_equal [ [], "neither, the big one" ], [ offered.reload.answer.selections, offered.answer.text ]
  end

  test "several numbers pick several options only where several may be chosen; a number not offered picks nothing" do
    several = ask_person("question" => "Which days?", "options" => %w[ Monday Tuesday Friday ], "multiple" => true)
    assert_equal "Assistant asks: Which days? 1 Monday, 2 Tuesday, 3 Friday. Reply with numbers, or in words.", texts_to_person.last
    reply "7"
    assert_equal "Reply with numbers from 1 to 3, or in words.", texts_to_person.last
    reply "1, 3"
    assert_equal %w[ Monday Friday ], several.reload.answer.selections

    one = ask_person("question" => "Which day?", "options" => %w[ Monday Tuesday ])
    reply "1 2"
    reply "4"
    assert_equal "Reply with one number from 1 to 2, or in words.", texts_to_person.last
    assert one.reload.awaiting_person?
    assert_equal 2, ApprovalText.last.attempts
    reply "2"
    assert_equal [ "Tuesday" ], one.reload.answer.selections
  end

  test "a question that waits a day is answered by text all day, unlike an approval's thirty minutes; a text with no words answers nothing" do
    invocation = ask_person("question" => "Which day?", "options" => %w[ Monday Tuesday ], "wait" => false, "expires_in_hours" => 24)
    assert_equal invocation.expires_at, ApprovalText.sole.expires_at

    travel ApprovalText::LASTS + 1.hour do
      reply "", id: 2902
      assert invocation.reload.awaiting_person?
      assert_enqueued_with job: TextReceiveJob, args: [ "2902" ]

      reply "1", id: 2950
      assert_equal [ "Monday" ], invocation.reload.answer.selections
    end
  end

  test "three numbers that pick nothing close the question by text; a right number after answers nothing" do
    invocation = ask_person("question" => "Which day?", "options" => %w[ Monday Tuesday ])
    3.times { reply "7" }
    assert_equal "That question is closed here. Answer it in the app.", texts_to_person.last

    sent = texts_to_person.size
    reply "2", id: 2903
    assert invocation.reload.awaiting_person?
    assert_equal sent, texts_to_person.size
    assert_enqueued_with job: TextReceiveJob, args: [ "2903" ]
  end

  test "a YES with a code answers the approval it was texted for, not a question texted after it" do
    approval = ask_to_text
    right = code
    question = ask_person("question" => "Which day?", "options" => %w[ Monday Tuesday ])

    reply "YES #{right}"
    assert approval.reload.approved?
    assert question.reload.awaiting_person?
  end

  test "a reply after the question has closed reaches the agent's thread and answers nothing" do
    invocation = ask_person("question" => "Which day?", "options" => %w[ Monday Tuesday ])
    invocation.update!(expires_at: 1.minute.ago)
    sent = texts_to_person.size

    reply "2", id: 2901
    assert_nil invocation.reload.answer
    assert_equal sent, texts_to_person.size
    assert_enqueued_with job: TextReceiveJob, args: [ "2901" ]
  end

  # A message whose provider never said whether it went (Dispatch), once a
  # person must say: texted, and answered WENT or DIDN'T.
  test "a message still unknown is texted to the person, and WENT says it went, once" do
    dispatch = unknown_whether_went("On my way.")

    assert_equal "Did Assistant's text to 4165550199 go? Check the phone or voip.ms's message log, then reply WENT or DIDN'T.", texts_to_person.sole
    assert_equal :dispatch, ApprovalText.sole.kind
    reply "went"
    assert_equal [ "sent", @user ], [ dispatch.reload.state, dispatch.closed_by ]
    assert_equal "Got it. Assistant knows it went.", texts_to_person.last

    sent = texts_to_person.size
    reply "didn't", id: 2910
    assert dispatch.reload.sent?, "said once"
    assert_equal sent, texts_to_person.size
    assert_enqueued_with job: TextReceiveJob, args: [ "2910" ]
  end

  test "DIDN'T says it didn't go; other words reach the agent's thread" do
    dispatch = unknown_whether_went("On my way.")
    reply "who is this?", id: 2911
    assert dispatch.reload.unknown?
    assert_enqueued_with job: TextReceiveJob, args: [ "2911" ]

    travel ApprovalText::LASTS + 1.hour # longer than an approval waits
    reply "Did not go", id: 2912
    assert_equal [ "not_sent", @user ], [ dispatch.reload.state, dispatch.closed_by ]
    assert_equal "Got it. Assistant knows it didn't go.", texts_to_person.last
  end

  test "a message found to have gone, or refused, texts no one" do
    went, refused = %w[ a b ].map do |call|
      invocation = @conversation.invocations.create!(task_id: "7", call_id: "sent_#{call}", tool_name: "send_text",
        arguments: { "to" => "4165550199", "body" => "On my way #{call}." }, digest: "d", state: "failed", error: Invocation::LOST)
      Dispatch.record(invocation, tool_name: "send_text", sender: @agent.phone_number,
        fingerprint: Dispatch.fingerprint("send_text", @agent.phone_number, "4165550199", call))
    end

    perform_enqueued_jobs(only: ApprovalTextJob) do
      went.confirm("10863123")
      refused.refused
    end
    assert_equal [ "sent", "not_sent" ], [ went.reload.state, refused.reload.state ]
    assert_empty texts_to_person
    assert_equal 0, ApprovalText.count
  end

  test "a question already answered, or past its time, is not texted" do
    phone = ApprovalPhone.find_by!(user: @user)
    phone.update!(confirmed_at: nil) # asked before her phone was confirmed: nothing texted then
    answered = ask_person("question" => "Which day?", "options" => %w[ Monday Tuesday ])
    lapsed = ask_person("question" => "Which room?", "options" => [ "Room 2", "Room 5" ], "wait" => false, "expires_in_hours" => 1)
    answered.answer!(selections: [ "Monday" ], text: "", by: @user)
    phone.update!(confirmed_at: Time.current)

    travel 2.hours
    perform_enqueued_jobs(only: ApprovalTextJob) { [ answered, lapsed ].each { ApprovalText.offer(it.reload, @user) } }
    assert_empty texts_to_person
    assert_equal 0, ApprovalText.count
  end

  test "a day on, WENT by text says nothing; whether it went waits on the web" do
    dispatch = unknown_whether_went("On my way.")
    travel ApprovalText::WENT_LASTS + 1.minute

    reply "WENT", id: 2915
    assert dispatch.reload.unknown?
  end

  test "a message already said on the web takes no answer by text" do
    dispatch = unknown_whether_went("On my way.")
    dispatch.close(went: false, by: @user)
    sent = texts_to_person.size

    reply "WENT", id: 2913
    assert dispatch.reload.not_sent?
    assert_equal sent, texts_to_person.size
  end

  test "a send texted for its approval is texted again once unknown, and WENT answers it, not a question texted since" do
    invocation = ask_to_text("On my way.")
    reply "yes #{code}"
    assert invocation.reload.approved?
    dispatch = unknown_whether_went("On my way.", invocation: invocation)
    assert_match(/\ADid Assistant's text to 4165550199 go\?/, texts_to_person.last)
    question = ask_person("question" => "Which day?", "options" => %w[ Monday Tuesday ])

    reply "WENT", id: 2914
    assert dispatch.reload.sent?
    assert question.reload.awaiting_person?
  end

  test "approval texts are off by default, even on a self-serve workspace: the owner gets the in-app card and email, never a text" do
    install_email_settings
    assert User.new.when_missed_email?, "Then email me, until she picks otherwise or ticks the box"
    @agent.workspace.update!(self_serve: true)
    @user.update!(when_missed: "email")
    ActionMailer::Base.deliveries.clear
    @calls += 1
    @conversation.reload
    arguments = { "to" => "4165550199", "body" => "Your parcel is here." }
    payload = invocation_payload(@conversation, tool: "send_text", arguments: arguments, call_id: "send_#{@calls}")
    perform_enqueued_jobs(only: [ ApprovalTextJob, MailDeliveryJob ]) do
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: payload[:callId], tool: "send_text", arguments: arguments, digest: payload[:digest])
    end
    invocation = @conversation.invocations.find_by!(call_id: payload[:callId])

    assert invocation.awaiting_person?
    assert_empty texts_to_person
    assert_empty ApprovalText.all
    assert_equal 1, ActionMailer::Base.deliveries.size
    assert_equal [ @user.email ], ActionMailer::Base.deliveries.sole.to

    get approvals_path
    assert_response :success
    assert_includes response.body, approval_path(invocation)
    assert_includes response.body, Invocation::Card.new(invocation).title
  ensure
    remove_email_settings
  end

  # The agent's old switch (agents.texts_approvals) no longer texts anything: only her own choice does.
  test "on App only on a self-serve workspace, YES reply does not answer and a queued approval text job does not send, whatever the agent's old switch" do
    @agent.workspace.update!(self_serve: true)
    @agent.update!(texts_approvals: true)
    @user.update!(when_missed: "app")
    invocation = ask_to_text("Your parcel is here.")
    assert_empty ApprovalText.all
    approval_text = ApprovalText.create!(invocation: invocation, user: @user, agent: @agent, code: "1234",
      version: Invocation::Card.new(invocation).version, expires_at: 30.minutes.from_now)
    @forms.clear

    ApprovalTextJob.perform_now(approval_text, "ask")
    assert_empty texts_to_person

    reply("YES #{approval_text.code}")

    assert invocation.reload.awaiting_person?
    assert_nil approval_text.reload.answered_at
    assert_empty texts_to_person
  end

  # A member's tick is her own choice. What she sees is the card on her own cell,
  # from the shared agent's number; the owner, on App only, gets no text, and the agent's old switch is left off.
  test "a member who ticks the box gets the shared agent's card on her own cell, and YES with its code allows it" do
    member = create_user(name: "Kim")
    @agent.workspace.memberships.create!(user: member, role: "member")
    assert ApprovalPhone.ask(member, "(604) 555-0177", agent: @agent, text_consent: true)
    member.approval_phone.update!(confirmed_at: Time.current)
    assert member.reload.when_missed_text?, "her tick picked Then text me"
    @user.update!(when_missed: "app")
    assert_not @agent.reload.texts_approvals?

    invocation = ask_to_text("Your parcel is here.")

    to_member = texts_in(@forms.select { it["dst"] == "6045550177" })
    assert_match ASK, to_member.sole
    assert_equal [ @agent.phone_number ], @forms.select { it["dst"] == "6045550177" }.map { it["did"] }.uniq, "from the shared agent's number"
    assert_empty texts_to_person, "the owner, on App only, gets none"

    reply "YES #{to_member.sole[ASK, 2]}", from: "6045550177"
    assert invocation.reload.approved?
    assert_equal member, invocation.approval.decided_by
  end

  test "on Then text me, a small approval is texted and YES with the code approves even outside a self-serve workspace, whatever the agent's old switch" do
    assert_not @agent.workspace.self_serve?
    assert @user.when_missed_text?
    @agent.update!(texts_approvals: false)
    invocation = ask_to_text("Your parcel is here.")

    assert_match ASK, texts_to_person.sole
    reply("YES #{code}")

    assert invocation.reload.approved?
    assert_equal @user, invocation.approval.decided_by
  end

  # Card texts are opt-in, every kind of card: on App only or Then email me, a card stays in the app and by email.
  test "on App only, an ask_person question is not texted, nor is a question text already queued sent" do
    @user.update!(when_missed: "app")
    question = ask_person("question" => "Which day?", "options" => %w[ Monday Tuesday ])

    assert question.awaiting_person?
    assert_not ApprovalText.offered?(question, @user)
    assert_empty ApprovalText.all
    assert_empty texts_to_person

    queued = ApprovalText.create!(invocation: question, user: @user, agent: @agent, code: "1234",
      version: Invocation::Card.new(question).version, expires_at: question.expires_at)
    ApprovalTextJob.perform_now(queued, "ask")
    assert_empty texts_to_person
  end

  test "on Then email me, a message unknown whether it went is not texted, nor is one already queued sent" do
    @user.update!(when_missed: "email")
    dispatch = unknown_whether_went("On my way.")

    assert dispatch.reload.unknown?
    assert_not ApprovalText.offered?(dispatch.invocation, @user)
    assert_empty ApprovalText.all
    assert_empty texts_to_person

    queued = ApprovalText.create!(invocation: dispatch.invocation, user: @user, agent: @agent, code: "1234",
      version: Invocation::Card.new(dispatch.invocation).version, expires_at: ApprovalText::WENT_LASTS.from_now)
    ApprovalTextJob.perform_now(queued, "ask")
    assert_empty texts_to_person
  end

  test "with two approval asks open, YES with the older ask's code approves the older ask and leaves the newer ask open" do
    first = ask_to_text("First parcel.")
    first_code = texts_to_person.last[ASK, 2]
    second = ask_to_text("Second parcel.")
    second_text = ApprovalText.find_by!(invocation: second)
    second_text.update!(code: format("%04d", (first_code.to_i + 1) % 10_000)) if second_text.code == first_code
    second_code = second_text.code

    reply "YES #{first_code}", id: 3101
    assert first.reload.approved?, "older open ask is approved by its code"
    assert second.reload.awaiting_person?, "newer open ask stays open"
    assert_equal 0, ApprovalText.find_by!(invocation: second).attempts
    assert_equal "Got it. Assistant is going ahead.", texts_to_person.last
    assert_no_enqueued_jobs only: TextReceiveJob

    reply "YES #{second_code}", id: 3102
    assert second.reload.approved?, "newer open ask is still answerable after older is approved"
  end

  test "with two approval asks open, answering the newer ask leaves the older ask answerable by NO, and duplicate callbacks never double-apply" do
    first = ask_to_text("First parcel.")
    second = ask_to_text("Second parcel.")
    second_code = texts_to_person.last[ASK, 2]

    reply "YES #{second_code}", id: 3201
    assert second.reload.approved?
    assert first.reload.awaiting_person?

    sent = texts_to_person.size
    perform_enqueued_jobs(only: [ ApprovalTextReplyJob, ApprovalTextJob ]) { get text_webhook_path(TOKEN, id: 3201) }
    assert_equal sent, texts_to_person.size, "replayed YES callback sends no extra text"
    assert_equal 0, ApprovalText.find_by!(invocation: first).attempts

    reply "NO", id: 3202
    assert first.reload.denied?, "NO declines the remaining live older ask"
    assert_equal "OK, Assistant won't go ahead.", texts_to_person.last
    assert_no_enqueued_jobs only: TextReceiveJob

    third = ask_to_text("Third parcel.")
    fourth = ask_to_text("Fourth parcel.")
    reply "NO", id: 3203
    assert fourth.reload.denied?
    assert third.reload.awaiting_person?

    sent = texts_to_person.size
    perform_enqueued_jobs(only: [ ApprovalTextReplyJob, ApprovalTextJob ]) { get text_webhook_path(TOKEN, id: 3203) }
    assert third.reload.awaiting_person?, "replayed NO callback never denies the second open ask"
    assert_equal sent, texts_to_person.size
  end

  test "with two approval asks open, a late YES for a decided ask spends no try on the live ask, and a wrong code targets the live ask" do
    first = ask_to_text("First parcel.")
    first_code = texts_to_person.last[ASK, 2]
    second = ask_to_text("Second parcel.")
    second_code = texts_to_person.last[ASK, 2]

    first.approve!(by: @user)
    sent = texts_to_person.size
    reply "YES #{first_code}", id: 3301
    assert second.reload.awaiting_person?
    assert_equal 0, ApprovalText.find_by!(invocation: second).attempts
    assert_equal sent, texts_to_person.size, "late YES for decided older ask is absorbed silently"
    assert_no_enqueued_jobs only: TextReceiveJob

    third = ask_to_text("Third parcel.")
    third_code = texts_to_person.last[ASK, 2]
    fourth = ask_to_text("Fourth parcel.")
    fourth_code = texts_to_person.last[ASK, 2]
    fourth.approve!(by: @user)
    second.approve!(by: @user)
    wrong = (%w[ 0000 0001 0002 0003 0004 ] - [ first_code, second_code, third_code, fourth_code ]).first

    reply "YES #{wrong}", id: 3302
    assert_equal 1, ApprovalText.find_by!(invocation: third).attempts
    assert_equal "That code doesn't match. Reply YES #{third_code} to allow it, or NO.", texts_to_person.last
  end

  test "with two approval asks open, a reply predating the newer ask still answers the older ask" do
    first = ask_to_text("First parcel.")
    first_code = texts_to_person.last[ASK, 2]
    travel 5.minutes
    second = ask_to_text("Second parcel.")

    reply "YES #{first_code}", id: 3401, at: 3.minutes.ago
    assert first.reload.approved?
    assert second.reload.awaiting_person?
  end

  test "with two open approval asks and App only chosen since, YES with either code approves nothing and sends no text" do
    first = ask_to_text("First parcel.")
    first_code = texts_to_person.last[ASK, 2]
    second = ask_to_text("Second parcel.")
    second_code = texts_to_person.last[ASK, 2]
    @user.update!(when_missed: "app")
    @forms.clear

    reply "YES #{first_code}", id: 3501
    reply "YES #{second_code}", id: 3502
    assert first.reload.awaiting_person?
    assert second.reload.awaiting_person?
    assert_empty texts_to_person
  end

  # Telnyx signs each text it posts (TelnyxTextsController): a signed reply is
  # as good as voip.ms's own listing, so it answers an approval text the same
  # way, through the same ApprovalText, and the ask and its answer go out
  # through Telnyx from a Telnyx number.
  test "on a Telnyx number the ask goes through Telnyx, and a signed YES with the code allows the card, once, as by voip.ms" do
    signing_key = Ed25519::SigningKey.generate
    TelnyxNumber.create!(number: @agent.phone_number, messaging_profile_id: "profile-#{@agent.phone_number}", registered_at: Time.current)
    previous = Rails.application.config.x.telnyx.dup
    Rails.application.config.x.telnyx.merge!(api_key: "SyntheticTelnyxKeyForTests", pool: [ @agent.phone_number ],
      public_key: Base64.strict_encode64(signing_key.verify_key.to_bytes))
    telnyx_texts = []
    stub_request(:post, "https://api.telnyx.com/v2/messages").to_return do |request|
      telnyx_texts << JSON.parse(request.body)
      { status: 200, body: { data: { id: "out-#{telnyx_texts.size}" } }.to_json }
    end

    invocation = ask_to_text
    ask = telnyx_texts.sole
    assert_equal [ "+16475550123", "+1#{MOBILE}" ], ask.values_at("from", "to")
    right = ask["text"][ASK, 2]
    assert right, ask["text"]

    event = { data: { event_type: "message.received", payload: { id: "in-yes", text: "yes #{right}",
      from: { phone_number: "+1#{MOBILE}" }, to: [ { phone_number: "+16475550123" } ] } } }.to_json
    2.times do
      now = Time.current.to_i.to_s
      perform_enqueued_jobs(only: [ ApprovalTextReplyJob, ApprovalTextJob ]) do
        post "/telnyx/texts", params: event, headers: { "Content-Type" => "application/json",
          "Telnyx-Signature-Ed25519" => Base64.strict_encode64(signing_key.sign("#{now}|#{event}")), "Telnyx-Timestamp" => now }
      end
      assert_response :ok
    end

    assert invocation.reload.approved?
    assert_equal @user, invocation.approval.decided_by
    assert_equal [ "Got it. Assistant is going ahead." ], telnyx_texts.drop(1).map { it["text"] }, "answered once, its second post read as the same text"
    assert_no_enqueued_jobs only: TextReceiveJob # an answer never reaches the agent's thread
    assert_empty @forms.select { it["dst"] == MOBILE }, "voip.ms sends nothing for a Telnyx number"
  ensure
    Rails.application.config.x.telnyx.replace(previous) if previous
  end

  # Telnyx's ids are UUIDs, kept whole (ApprovalTextReplyJob): two different
  # signed replies are two texts, so a YES with the right code after a wrong
  # one still allows the card, never read as a repeat of the first.
  test "on a Telnyx number a signed YES with the right code after a wrong one, each its own id, allows the card" do
    TelnyxNumber.create!(number: @agent.phone_number, messaging_profile_id: "profile-#{@agent.phone_number}", registered_at: Time.current)
    signing_key = Ed25519::SigningKey.generate
    previous = Rails.application.config.x.telnyx.dup
    Rails.application.config.x.telnyx.merge!(api_key: "SyntheticTelnyxKeyForTests", pool: [ @agent.phone_number ],
      public_key: Base64.strict_encode64(signing_key.verify_key.to_bytes))
    telnyx_texts = []
    stub_request(:post, "https://api.telnyx.com/v2/messages").to_return do |request|
      telnyx_texts << JSON.parse(request.body)
      { status: 200, body: { data: { id: "out-#{telnyx_texts.size}" } }.to_json }
    end

    invocation = ask_to_text
    right = telnyx_texts.sole["text"][ASK, 2]
    wrong = right == "1111" ? "2222" : "1111"

    { "in-a-7f3e" => "yes #{wrong}", "in-b-9c21" => "yes #{right}" }.each do |id, text|
      event = { data: { event_type: "message.received", payload: { id:, text:,
        from: { phone_number: "+1#{MOBILE}" }, to: [ { phone_number: "+16475550123" } ] } } }.to_json
      now = Time.current.to_i.to_s
      perform_enqueued_jobs(only: [ ApprovalTextReplyJob, ApprovalTextJob ]) do
        post "/telnyx/texts", params: event, headers: { "Content-Type" => "application/json",
          "Telnyx-Signature-Ed25519" => Base64.strict_encode64(signing_key.sign("#{now}|#{event}")), "Telnyx-Timestamp" => now }
      end
      assert_response :ok
    end

    assert invocation.reload.approved?
    assert_equal [ "That code doesn't match. Reply YES #{right} to allow it, or NO.", "Got it. Assistant is going ahead." ],
      telnyx_texts.drop(1).map { it["text"] }
  ensure
    Rails.application.config.x.telnyx.replace(previous) if previous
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

    def ask_person(arguments)
      @calls += 1
      @conversation.reload
      payload = invocation_payload(@conversation, tool: "ask_person", arguments: arguments, call_id: "ask_#{@calls}")
      perform_enqueued_jobs(only: ApprovalTextJob) do
        Invocation.receive(@conversation, task_id: payload[:taskId], call_id: payload[:callId], tool: "ask_person", arguments: arguments, digest: payload[:digest])
      end
      @conversation.invocations.find_by!(call_id: payload[:callId])
    end

    # A text the call handed voip.ms and then lost, checked and listed nowhere an hour on: unknown, for a person to say.
    def unknown_whether_went(body, invocation: nil)
      invocation ||= @conversation.invocations.create!(task_id: "7", call_id: "lost_#{@calls += 1}", tool_name: "send_text",
        arguments: { "to" => "4165550199", "body" => body }, digest: "d")
      invocation.update!(state: "failed", error: Invocation::LOST)
      dispatch = Dispatch.record(invocation, tool_name: "send_text", sender: @agent.phone_number,
        fingerprint: Dispatch.fingerprint("send_text", @agent.phone_number, "4165550199", body))
      travel Dispatch::NOT_LISTED_AFTER + 1.minute # and stays: the replies come after
      perform_enqueued_jobs(only: DispatchCheckJob, at: Time.current)
      perform_enqueued_jobs(only: ApprovalTextJob)
      assert dispatch.reload.unknown?
      dispatch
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
