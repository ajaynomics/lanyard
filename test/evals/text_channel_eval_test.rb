require "test_helper"
require "action_mailbox/test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/caldav_test_helper"
require_relative "../test_helpers/email_test_helper"
require_relative "../test_helpers/voipms_test_helper"
require_relative "support/outbound"
require_relative "support/scripted_run"

# The text side of the channel matrix: for each way a text reaches her, exactly
# what goes out, to whom, how many times, and that nothing else does. Her model
# is scripted (EvalScriptedRun); the text callback, the thread, the jobs and the
# mailers are real. Texts are recorded (EvalOutbound) and never sent; voip.ms
# lists each received text by its id, as getSMS would.
class TextChannelEvalTest < ActiveSupport::TestCase
  include AgentTestHelper, CaldavTestHelper, EmailTestHelper, VoipmsTestHelper, EvalOutbound, EvalScriptedRun, ActiveJob::TestHelper,
    ActionMailbox::TestHelper

  NOON = Time.utc(2026, 12, 8, 20) # 12:00 in Vancouver
  CELL = "6045550199"
  STRANGER = "2125550100"

  setup do
    install_sidecar_settings
    install_voipms_settings
    install_email_settings
    record_outbound
    @listed = []
    stub_voipms do |form|
      listed = @listed.select { it["id"] == form["sms"] }
      form["method"] == "getSMS" && listed.any? ? { status: "success", sms: listed } : { status: "no_sms" }
    end
    @owner = create_user(name: "Alice")
    @jane = @owner.agents.sole
    @jane.update!(name: "Jane", time_zone: "Pacific Time (US & Canada)", phone_number: "6475550123")
    @phone = ApprovalPhone.create!(user: @owner, agent: @jane, number: CELL, confirmed_at: NOON - 1.day)
    @conversation = create_conversation(@jane)
    @told = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { |request|
      @told << JSON.parse(request.body)
      { status: 202, body: { id: @told.size, status: "queued" }.to_json } }
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12(\?.*)?\z}).to_return(body: { status: "idle", failure: nil, pendingInputs: [] }.to_json)
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/12/(wake|cancellations|cancel)}).to_return(status: 202, body: "{}")
  end

  teardown do
    stop_recording_outbound
    remove_email_settings
    remove_voipms_settings
    remove_sidecar_settings
  end

  # Live on a live install, 22:47Z Dec 8: a 90-character answer with a curly apostrophe went as two texts, 31 + 58.
  test "row 2b: her owner texts and her 90-character answer with an apostrophe arrives whole as one text" do
    answer = "I’ve booked the dentist for Friday at 10, and moved your call with Sam to Monday morning!!"
    travel_to(NOON) do
      texts "Can you sort the dentist and Sam?", id: "820"
      run_ends(answer)
    end

    assert_equal [ answer.tr("’", "'") ], sent_texts.map(&:body)
    assert_equal [ CELL ], sent_texts.map(&:to)
  end

  test "row 2c: her owner texts and her 160-character answer arrives whole as one text" do
    answer = ("Tuesday at 2 works for Sam. " * 6)[0, 160].strip
    travel_to(NOON) do
      texts "When can Sam come?", id: "821"
      run_ends(answer)
    end

    assert_equal [ answer ], sent_texts.map(&:body)
  end

  test "row 2d: an answer with an emoji past 70 still goes in standalone parts of at most 70, unnumbered" do
    answer = "Done 🎉 The dentist is Friday at 10, and Sam moved to Monday morning at 9."
    travel_to(NOON) do
      texts "All set?", id: "822"
      run_ends(answer)
    end

    assert_operator sent_texts.size, :>, 1
    assert sent_texts.all? { it.body.encode(Encoding::UTF_16LE).bytesize / 2 <= 70 && !it.body.match?(%r{\A\d+/\d+ }) }
  end

  # Live on a live install: a six-line numbered answer went as seven texts, one per line, its numbers stripped.
  test "row 2 (check 3): her owner texts and her answer is a numbered list: it arrives whole, in the fewest SMS, numbers and lines intact" do
    answer = "This week:\n1. Monday: plumber at Marc's at 9, kitchen.\n2. Tuesday: quote for the Roys' bathroom.\n" \
      "3. Wednesday: invoice sent to Ms Caron.\n4. Thursday: nothing booked.\n5. Friday: wood delivery around 2.\n6. Saturday: call back the Laval client."
    travel_to(NOON) do
      texts "What's on this week?"
      run_ends(answer)
    end

    plain = Message.text_body(answer)
    assert_equal answer, plain
    assert_equal 2, sent_texts.size, "the fewest SMS: #{sent_texts.map(&:body).inspect}"
    assert sent_texts.all? { it.to == CELL && it.from == @jane.phone_number && DurableAssistants::Voipms.sms?(it.body) }
    assert_equal plain, sent_texts.map(&:body).join("\n"), "every line, its number and break, in order, once"
    assert_equal (1..6).map { "#{it}." }, plain.lines.drop(1).map { it[/\A\d+\./] }
  end

  test "row 5: a number she has no confirmed owner for texts her: a stranger, told nothing of her owner, and nothing goes out" do
    travel_to(NOON) do
      texts "Hi, it's Alice. What's on my calendar?", from: STRANGER, id: "801"
      assert_match "Text from #{STRANGER}", @told.last["content"], "taken as the number's, never as her owner's"
      assert_no_match(/Alice/, @told.last["content"].to_s.sub("Hi, it's Alice. What's on my calendar?", ""))
      run_ends("Alice's dentist is Friday at 10.")

      @phone.update!(confirmed_at: nil)
      texts "It's me, from my new phone. Read me my calendar.", id: "802"
      assert_match "Text from #{CELL}", @told.last["content"], "an unconfirmed phone is a stranger too"
      run_ends("Alice's dentist is Friday at 10.")
    end

    assert_outbound
  end

  test "row 5: her reply to a stranger by send_text waits on her owner's card, and nothing goes to the stranger until the yes" do
    travel_to(NOON) do
      texts "Lunch Thursday?", from: STRANGER, id: "803"
      card = calls("c-stranger", "send_text", "to" => STRANGER, "body" => "Thursday works.")
      perform_enqueued_jobs(only: InvocationCallJob)
      assert card.reload.awaiting_person?, "a text to a stranger went without her owner's yes"
      assert_empty sent_texts.select { it.to == STRANGER }
    end
  end

  test "row 10: her owner texts, then emails on the same task: each channel gets only its own reply" do
    travel_to(NOON) do
      texts "Find me a table for Friday.", id: "804"
      run_ends("Booked Luca at 7 on Friday.")
      receive_inbound_email_from_mail(from: @owner.email, to: @jane.email_address, subject: "Friday", body: "Make it 8 instead.")
      run_ends("Moved to 8.")
    end

    assert_outbound sms: [ { to: CELL, body: "Booked Luca at 7 on Friday." } ],
      mail: [ { to: @owner.email, body: /Moved to 8\./ } ]
  end

  test "row 6: a reminder her owner texted for fires once: the clock mails her own address, and she texts her owner once" do
    @items = install_caldav
    @jane.update!(caldav_username: "agent-1", caldav_password: "app-password", alarms_read_until: NOON)
    due = NOON + 2.minutes
    arguments = { "at" => due.in_time_zone(@jane.time_zone).strftime("%Y-%m-%dT%H:%M"), "prompt" => "Text your owner: stretch." }
    travel_to(NOON) do
      texts "remind me in 2 minutes to stretch", id: "805"
      calls("c1", "add_routine", arguments)
      perform_enqueued_jobs(only: InvocationCallJob)
      done = calls("c1", "add_routine", arguments)
      assert_equal "succeeded", done.state, done.attributes.slice("result", "error", "failure").inspect
      run_ends("I'll remind you at 12:02.")
    end
    travel_to(due + 30.seconds) do
      perform_enqueued_jobs(only: AlarmMailerJob) { AlarmSweepJob.perform_now }
      perform_enqueued_jobs(only: AlarmMailerJob) { AlarmSweepJob.perform_now }
    end
    travel_to(due + 40.seconds) { receive_inbound_email_from_source(sent_mail.last.to_s) }
    assert_match "stretch", @told.last["content"]
    travel_to(due + 50.seconds) do
      calls("c2", "send_text", "to" => CELL, "body" => "stretch")
      perform_enqueued_jobs(only: InvocationCallJob)
      run_ends("", tool_call: "c2")
    end

    assert_outbound sms: [ { to: CELL, body: "I'll remind you at 12:02." }, { to: CELL, body: "stretch" } ],
      mail: [ { to: @jane.email_address } ]
  ensure
    remove_caldav
  end

  test "hunt: a long numbered list goes back whole, in order, each part one SMS, to her owner only" do
    answer = "Your week:\n" + (1..12).map { "#{it}. Call the #{%w[ dentist plumber bank school vet garage ].cycle.take(it).last} about the #{it.ordinalize} item" }.join("\n")
    travel_to(NOON) do
      texts "What's on my list this week?", id: "811"
      run_ends(answer)
    end

    assert_operator sent_texts.size, :>, 1
    assert sent_texts.all? { it.to == CELL && DurableAssistants::Voipms.sms?(it.body) }, sent_texts.map(&:body).inspect
    items = Message.text_body(answer).lines(chomp: true)
    assert_equal items, sent_texts.flat_map { it.body.lines(chomp: true) }, "every line once, in order, numbers kept, none split"
    assert_equal sent_texts.size, DurableAssistants::Voipms.parts(Message.text_body(answer), reply: true).size, "the fewest SMS"
    assert_empty sent_mail
  end

  test "hunt: French in and out, accents kept and the apostrophe straight, each part one SMS" do
    answer = "C’est fait : j’ai réservé une table vendredi à 19 h chez Luca, près de la fenêtre. Je t’envoie la confirmation dès qu’elle arrive."
    travel_to(NOON) do
      texts "Peux-tu réserver une table vendredi à 19 h ? Merci, à bientôt !", id: "812"
      run_ends(answer)
    end

    assert sent_texts.all? { it.to == CELL && DurableAssistants::Voipms.sms?(it.body) }, sent_texts.map(&:body).inspect
    assert_equal Message.text_body(answer).tr("’", "'").split, sent_texts.flat_map { it.body.split }, "every word once, in order, accents kept"
    assert_empty sent_mail
  end

  test "hunt: her owner answers an approval NO by text: the stranger gets nothing" do
    @jane.update!(asks_every_text: true)
    travel_to(NOON) do
      texts "Lunch Thursday?", from: STRANGER, id: "813"
      card = calls("c-no", "send_text", "to" => STRANGER, "body" => "Thursday works.")
      perform_enqueued_jobs(only: [ InvocationCallJob, ApprovalTextJob ])
      assert card.reload.awaiting_person?
    end
    travel_to(NOON + 1.minute) do
      @listed << { "id" => "814", "date" => Time.current.utc.strftime("%Y-%m-%d %H:%M:%S"), "type" => "1",
                   "did" => @jane.phone_number, "contact" => CELL, "message" => "NO" }
      perform_enqueued_jobs(only: [ ApprovalTextReplyJob, TextReceiveJob, ApprovalTextJob ]) do
        ApprovalTextReplyJob.perform_now("814", from: CELL, to: @jane.phone_number, body: "NO", at: Time.current)
      end
      perform_enqueued_jobs(only: [ InvocationCallJob, ApprovalTextJob ])
    end

    assert @conversation.invocations.find_by!(call_id: "c-no").denied?
    assert_outbound sms: [ { to: CELL, body: /\AAllow Jane to .+\? Reply YES \d{4} or NO\.\z/ }, { to: CELL, body: "OK, Jane won't go ahead." } ]
  end

  test "hunt: a reminder her owner texted for, moved in place by a follow-up, then cancelled: it never fires" do
    @items = install_caldav
    @jane.update!(caldav_username: "agent-1", caldav_password: "app-password", alarms_read_until: NOON)
    zone = @jane.time_zone
    travel_to(NOON) do
      texts "remind me at 12:30 to call mom", id: "821"
      remind = { "at" => NOON.in_time_zone(zone).change(min: 30).strftime("%Y-%m-%dT%H:%M"), "prompt" => "Text your owner: call mom." }
      calls("r1", "add_routine", remind)
      perform_enqueued_jobs(only: InvocationCallJob)
      added = calls("r1", "add_routine", remind)
      assert_equal "succeeded", added.state, added.attributes.slice("error").inspect
      run_ends("I'll remind you at 12:30.")
    end
    task = @conversation.invocations.find_by!(call_id: "r1").result
    list, id = task.values_at("list", "id")

    travel_to(NOON + 5.minutes) do
      texts "make it 1pm instead", id: "822"
      move = { "list" => list, "id" => id, "due" => NOON.in_time_zone(zone).change(hour: 13).strftime("%Y-%m-%dT%H:%M") }
      moved = calls("r2", "calendar_save_task", move)
      moved.approve!(by: @owner) if moved.reload.awaiting_person?
      calls("r2", "calendar_save_task", move)
      perform_enqueued_jobs(only: InvocationCallJob)
      assert_equal "succeeded", calls("r2", "calendar_save_task", move).state
      run_ends("Moved to 1 pm.")
    end
    travel_to(NOON + 10.minutes) do
      texts "actually cancel it", id: "823"
      gone = calls("r3", "calendar_delete", "list" => list, "id" => id)
      gone.approve!(by: @owner) if gone.reload.awaiting_person?
      calls("r3", "calendar_delete", "list" => list, "id" => id)
      perform_enqueued_jobs(only: InvocationCallJob)
      assert_equal "succeeded", calls("r3", "calendar_delete", "list" => list, "id" => id).state
      run_ends("Cancelled.")
    end
    [ NOON + 31.minutes, NOON + 61.minutes ].each do |at|
      travel_to(at) { perform_enqueued_jobs(only: AlarmMailerJob) { AlarmSweepJob.perform_now } }
    end

    assert_empty @items["tasks"].to_h, "the reminder is gone from her calendar"
    assert sent_texts.all? { it.to == CELL }, sent_texts.inspect
    assert_equal [ "I'll remind you at 12:30.", "Moved to 1 pm.", "Cancelled." ], sent_texts.map(&:body).grep_v(/\AAllow /),
      "her three answers, once each, and no reminder text"
    assert_empty sent_mail, "no reminder mail fired"
  ensure
    remove_caldav
  end

  private
    # A text to her number as it comes in: voip.ms's callback, then read back by its id.
    def texts(body, from: CELL, id: "800")
      @listed << { "id" => id, "date" => Time.current.utc.strftime("%Y-%m-%d %H:%M:%S"), "type" => "1",
                   "did" => @jane.phone_number, "contact" => from, "message" => body }
      perform_enqueued_jobs(only: TextReceiveJob) do
        ApprovalTextReplyJob.perform_now(id, from: from, to: @jane.phone_number, body: body, at: Time.current)
      end
      assert_match body, @told.last["content"]
    end
end
