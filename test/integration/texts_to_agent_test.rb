require "test_helper"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"
require_relative "../test_helpers/push_test_helper"

# A text to an agent's number that isn't an answer to an approval text
# (ApprovalTextsTest) reaches the agent's thread, by text, from anyone: named
# as the person's when it comes from the confirmed phone (ApprovalPhone) of one
# of its workspace's members, else as the number's. Untrusted either way. The
# callback carries the text's words, sender and number, read as they came; one
# that leaves its words out (an older number's, an MMS) says only its id, and
# the text is read back from voip.ms, so these tests list each text where voip.ms would.
class TextsToAgentTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, VoipmsTestHelper, PushTestHelper, ActiveJob::TestHelper

  TOKEN = "s" * 40
  MOBILE = "6045550199"
  GSM7 = /\A[A-Za-z0-9 .,'!?é:@&]+\z/ # plain GSM-7: no curly quotes, no ê

  setup do
    @cache, Rails.cache = Rails.cache, ActiveSupport::Cache::MemoryStore.new # the test's own is a null store, which keeps nothing
    # A short name, as an install's is: the HELP for anyone fills one SMS with a name of up to 8 or so.
    @app_name, Rails.application.config.x.app[:name] = Rails.application.config.x.app[:name], "Office"
    install_sidecar_settings
    install_voipms_settings
    Rails.application.config.x.voipms.merge!(sms_token: TOKEN)
    @user = create_user(name: "Robin")
    @agent = @user.agents.sole
    @agent.update!(phone_number: "6475550123")
    @conversation = create_conversation(@agent)
    @phone = ApprovalPhone.create!(user: @user, agent: @agent, number: MOBILE, confirmed_at: Time.current)
    @received = []
    @forms = stub_voipms do |form|
      listed = @received.select { it["id"] == form["sms"] }
      form["method"] == "getSMS" && listed.any? ? { status: "success", sms: listed } : { status: "no_sms" }
    end
    @submissions = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { |request|
      @submissions << JSON.parse(request.body)
      { status: 202, body: { id: 1, status: "queued" }.to_json } }
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/12/wake}).to_return(status: 202, body: "{}")
  end

  teardown do
    Rails.cache = @cache
    Rails.application.config.x.app[:name] = @app_name
    remove_push_settings
    remove_voipms_settings
    remove_sidecar_settings
  end

  # The approved words (13 Dec), the install's name and support address in them.
  ENGLISH_STOP = "Office: you won't get more texts from this number. Reply START to get them again. Help: support@example.com"
  # The French STOP and the English START, named and with help, as the English STOP.
  FRENCH_STOP = "Office: plus de textos de ce numéro. Répondez START pour les réactiver. Aide : support@example.com"
  STARTED = [ "Office: texts from this number are back on. Msg frequency varies. Msg & data rates may apply. Reply HELP for help, STOP to opt out." ].freeze

  test "the STOP and START confirmations are the approved words, each text one SMS of plain GSM-7" do
    [ ENGLISH_STOP, FRENCH_STOP, *STARTED ].each do |words|
      assert_match GSM7, words
      assert DurableAssistants::Voipms.sms?(words), "one SMS: #{words}"
    end
  end

  test "a member's text from their confirmed phone reaches the agent's thread as theirs, by text" do
    text "Can you move my dentist to Friday?"

    content = words(@submissions.sole["content"])
    assert_match(/\A\[Text from Robin\./, content, "by text, from the person, named")
    assert_match Conversation::UNTRUSTED, content, "a text's sender can be forged, so it comes untrusted"
    assert_match "Can you move my dentist to Friday?", content
    assert_match "use send_text to #{MOBILE}", content, "the agent is told how to answer"
  end

  # A text's words reach the agent whole, codes and passwords too, from
  # anyone. Nothing is masked.
  test "a code in a text reaches the thread whole" do
    text "Your verification code is 482913. 551204 is your backup code."

    content = words(@submissions.sole["content"])
    assert_match "Your verification code is 482913. 551204 is your backup code.", content
    assert_no_match "[masked]", content
  end

  test "a password in a text from anyone reaches the thread whole" do
    text "my bank password is Hunter2!x9 and the code is 771020", from: "2125550100"

    assert_match "my bank password is Hunter2!x9 and the code is 771020", words(@submissions.sole["content"])
  end

  test "a code in an email reaches the thread whole" do
    @conversation.receive("Your code 482913 is below.", from: "robin@example.com", via: "Email", request_id: "email:#{@agent.id}:m1")

    assert_match "Your code 482913 is below.", words(@submissions.sole["content"])
  end

  test "digits with no code word beside them are left" do
    text "Meet at 1530 in room 2041, the 2027 fair."

    assert_match "Meet at 1530 in room 2041, the 2027 fair.", words(@submissions.sole["content"])
  end

  test "each text reaches the thread once: its callback again is the same message" do
    text "Running late", id: 700
    2.times { callback 700 }

    assert_equal 1, @submissions.map { it.slice("requestId", "content") }.uniq.size, "one message, by one request id"
  end

  # A carrier may hand one text over twice, each time under an id of its own: voip.ms did, a second
  # apart, and she answered twice. The same words from the same number to
  # hers within ReceivedText::COPY_WINDOW, ten seconds, with no text of hers to that number between, are one text.
  test "one text a carrier hands over twice, a second apart under two ids, reaches her thread once" do
    assert_equal 10.seconds, ReceivedText::COPY_WINDOW
    text "Running late", id: 710
    travel 1.second
    text "Running late", id: 711

    assert_equal 1, @submissions.size
    assert_equal "text:#{@agent.id}:710", @agent.conversation.submissions.sole.request_id, "the first one's"
  end

  test "a HELP a carrier hands over twice under two ids gets one reply" do
    sent = texts_back
    text "HELP", id: 905
    travel 1.second
    text "HELP", id: 906

    assert_equal 1, sent.count { it["method"] == "sendSMS" }
  end

  # "Yes" to one question, her answer texted back, then "Yes" to the next: two answers, however soon.
  test "the same words again after she texted that number back are a text of their own, however soon" do
    texts_back
    text "Yes", id: 740
    run_ends(740, "Shall I book Friday too?")
    travel 1.second
    text "Yes", id: 741

    assert_equal %w[ 740 741 ], @agent.conversation.submissions.order(:id).map { it.request_id.split(":").last }
  end

  # A text of hers to someone else is no answer to this one: its copy still goes nowhere.
  test "the same words after a text of hers to another number are still a copy" do
    texts_back
    text "Running late", id: 745
    texted_before(@agent, "4155550177") # it texted her first, so hers needs no consent (Agent::FirstTextConsent)
    @agent.text(to: "4155550177", body: "Hello")
    travel 1.second
    text "Running late", id: 746

    assert_equal 1, @submissions.size
  end

  test "other words within the window, the same words from another number, and the same words after it each reach her thread" do
    text "Running late", id: 720
    text "Running later", id: 721
    text "Running late", from: "4155550177", id: 722
    travel ReceivedText::COPY_WINDOW + 1.second
    text "Running late", id: 723

    assert_equal %w[ 720 721 722 723 ], @agent.conversation.submissions.order(:id).map { it.request_id.split(":").last }
  end

  test "a text her server couldn't take is tried again and still reaches her thread: a failed try is no copy of its retry" do
    tries = 0
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { |request|
      next { status: 503, body: "{}" } if (tries += 1) == 1
      @submissions << JSON.parse(request.body)
      { status: 202, body: { id: 1, status: "queued" }.to_json } }
    text "Running late", id: 730

    assert_operator tries, :>=, 2
    assert_equal 1, @submissions.size
  end

  test "anyone can text the agent: another number, an unconfirmed phone, or a confirmed one of someone outside the workspace reaches the thread as that number, untrusted" do
    outsider = create_user(name: "Mallory")
    ApprovalPhone.create!(user: outsider, agent: outsider.agents.sole, number: "6045550111", confirmed_at: Time.current)

    text "Hi from outside", from: "6045550111"
    text "Hi from a stranger", from: "2125550100"
    @phone.update!(confirmed_at: nil)
    text "Hi before confirming"

    contents = @submissions.map { words(it["content"]) }
    assert_equal 3, contents.size
    [ [ "6045550111", "Hi from outside" ], [ "2125550100", "Hi from a stranger" ], [ MOBILE, "Hi before confirming" ] ].zip(contents) do |(number, said), content|
      assert_match "Text from #{number}", content, "named by its number, never by a person"
      assert_match said, content
      assert_match Conversation::UNTRUSTED, content
      assert_match "use send_text to #{number}", content
    end
    assert contents.none? { it.include?("Mallory") || it.include?("Robin") }
    assert_empty @forms.select { it["method"].in?(%w[ sendSMS sendMMS ]) }, "nothing is texted back on its own"
  end

  test "a cell confirmed by people in two workspaces: a text from it to each one's assistant is that one's, named, and answered back by text" do
    kim = create_user(name: "Kim")
    kims = kim.agents.sole.tap { it.update!(phone_number: "6475550124") }
    create_conversation(kims, durable_id: "13")
    ApprovalPhone.create!(user: kim, agent: kims, number: MOBILE, confirmed_at: Time.current)
    to_kim = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/13/submissions").to_return { |request|
      to_kim << JSON.parse(request.body)
      { status: 202, body: { id: 2, status: "queued" }.to_json } }
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/13/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/13/wake}).to_return(status: 202, body: "{}")

    text "Move my dentist to Friday?"
    text "Book the vet for Monday?", to: kims.phone_number

    [ [ @submissions, "Robin" ], [ to_kim, "Kim" ] ].each do |sent, name|
      content = words(sent.sole["content"])
      assert_match(/\A\[Text from #{name}\./, content, "her own assistant knows her cell as hers")
      assert_match "Your final answer is texted back to #{MOBILE}", content
    end
    assert_no_match(/Robin/, words(to_kim.sole["content"]))
  end

  test "two members of one workspace on one cell: a text from it is the number's, named as neither, and not texted back" do
    sam = create_user(name: "Sam").tap { @agent.workspace.memberships.create!(user: it, role: "member") }
    ApprovalPhone.create!(user: sam, agent: @agent, number: MOBILE, confirmed_at: Time.current)

    text "Who am I?"

    content = words(@submissions.sole["content"])
    assert_match "Text from #{MOBILE}", content, "named by its number, never the first person found"
    assert_no_match(/Robin|Sam|texted back/, content)
  end

  # send_text takes only a North American number, so pointing her at it for
  # a +44 sender sends her at a tool that refuses it.
  test "a text from a number she can't text, as one from abroad, tells her it can't be texted back, not to use send_text" do
    text "Hi from London", from: "447700900123"

    content = words(@submissions.sole["content"])
    assert_match "Hi from London", content
    assert_match "447700900123 can't be texted back", content
    assert_no_match "send_text", content
  end

  # Live in conversation 11: the owner's text from her confirmed phone, named as hers,
  # still showed "Not from you". Her phone is hers; a stranger's number is not.
  test "a member's text from her confirmed phone shows as hers in the thread; a stranger's does not" do
    text "Can you move my dentist to Friday?"
    text "Hi from a stranger", from: "2125550100"

    shown = @submissions.each_with_index.map do |submission, index|
      @conversation.messages.create!(entry_key: index.to_s, entry_id: index, role: "user", content: words(submission["content"])).from_member?
    end

    assert_equal [ true, false ], shown.map(&:present?)
  end

  # A new person's first text waits on the agent's fresh Sprite (ConversationSettingUpTest):
  # one short text says so, whatever else they send meanwhile.
  test "a member's text while the agent's fresh Sprite starts gets one text back that she's getting set up, and only one" do
    sent = sprite_starting
    text "Hi, are you there?"
    text "Hello?"

    assert_equal 2, @submissions.size, "both reach the thread"
    setting_up = sent.select { it["method"] == "sendSMS" }
    assert_equal [ [ "She's getting set up. One moment.", @agent.phone_number, MOBILE ] ], setting_up.map { it.values_at("message", "did", "dst") }
    assert setting_up.sole["message"].length <= DurableAssistants::Voipms::SMS_LIMIT
    assert_match(/\A[A-Za-z0-9 .,'!?]+\z/, setting_up.sole["message"], "plain GSM-7, one SMS")
  end

  test "nobody is texted that she's getting set up once her Sprite has started, nor a stranger" do
    sent = sprite_starting
    text "Hi from a stranger", from: "2125550100"
    @conversation.record_sprite_image("registry.example/agent:1")
    text "Hi"

    assert_equal 2, @submissions.size
    assert_empty sent.select { it["method"] == "sendSMS" }
  end

  test "STOP, ARRET or ARRÊT, alone in any case, stops her texting that number, answered in its language: one confirmation, in the word's language, and nothing reaches her thread" do
    sent = texts_back
    text " stop "
    text "Arrêt", from: "2125550100"
    text "ARRET", from: "2125550100"
    text "arret", from: "2125550111"

    assert_empty @submissions, "a stop asks nothing of her"
    assert @agent.reload.texts_stopped?(MOBILE)
    assert @agent.texts_stopped?("2125550100")
    confirmations = sent.select { it["method"] == "sendSMS" }
    assert_equal [ @agent.phone_number ], confirmations.map { it["did"] }.uniq
    assert_equal({ MOBILE => [ ENGLISH_STOP ], "2125550100" => [ FRENCH_STOP ], "2125550111" => [ FRENCH_STOP ] },
      confirmations.group_by { it["dst"] }.transform_values { it.map { it["message"] } }, "one each, not again for a second stop")
  end

  # START after ARRET sends one compliant Code 611 confirmation naming the install with HELP, STOP, frequency and rates.
  test "START after ARRET sends one compliant confirmation text naming the install" do
    sent = texts_back
    text "ARRET"
    text "START"
    started = sent.select { it["method"] == "sendSMS" }.map { it["message"] }.last
    assert_equal STARTED.sole, started
    assert_no_match(/\u00a0/, started)
  end

  test "after STOP her answers to that number aren't texted back, and she's told not to text it; START turns texts back on" do
    sent = texts_back
    text "STOP"
    text "Can you move my dentist to Friday?", id: 801
    assert_match "#{MOBILE} texted STOP", words(@submissions.sole["content"])
    run_ends(801, "Done.")
    assert_equal [ ENGLISH_STOP ], sent.select { it["method"] == "sendSMS" }.map { it["message"] }

    text " Start"
    assert_not @agent.reload.texts_stopped?(MOBILE)
    assert_equal [ ENGLISH_STOP, *STARTED ], sent.select { it["method"] == "sendSMS" }.map { it["message"] }, "one compliant confirmation text"
    assert_equal 1, @submissions.size, "START asks nothing of her either"

    text "And Saturday?", id: 802
    run_ends(802, "Saturday too.")
    assert_equal "Saturday too.", sent.select { it["method"] == "sendSMS" }.last["message"]
  end

  # The opt-out words carriers expect, each the whole text, any case, its closing punctuation and spaces aside.
  %w[ STOP STOPALL UNSUBSCRIBE CANCEL END QUIT ARRET ARRÊT ].each do |word|
    test "#{word} alone opts that number out: one confirmation, nothing reaches her thread" do
      sent = texts_back
      text word.downcase

      assert @agent.reload.texts_stopped?(MOBILE)
      assert_empty @submissions
      assert_equal 1, sent.count { it["method"] == "sendSMS" }
    end
  end

  [ "Stop.", " unsubscribe! " ].each do |words|
    test "#{words.inspect} opts that number out, its punctuation and spaces aside" do
      text words

      assert @agent.reload.texts_stopped?(MOBILE)
      assert_empty @submissions
    end
  end

  # Every reply word the FCC names as revoking consent (47 CFR 64.1200(a)(10)), and its spellings.
  [ "stop", "quit", "end", "revoke", "opt out", "cancel", "unsubscribe", "Opt out.", "optout", "OPT  OUT" ].each do |words|
    test "#{words.inspect} revokes consent: that number is opted out" do
      text words

      assert @agent.reload.texts_stopped?(MOBILE)
      assert_empty @submissions
    end
  end

  [ "Start.", "start!" ].each do |words|
    test "#{words.inspect} turns texts back on, as START does, its punctuation aside" do
      sent = texts_back
      text "STOP"
      text words

      assert_not @agent.reload.texts_stopped?(MOBILE)
      assert_equal [ ENGLISH_STOP, *STARTED ], sent.select { it["method"] == "sendSMS" }.map { it["message"] }
      assert_empty @submissions
    end
  end

  test "a sentence holding a revocation word is an ordinary text" do
    [ "please stop texting me so much", "opt out of what?", "Revoke my access" ].each { text it }

    assert_not @agent.reload.texts_stopped?(MOBILE)
    assert_equal 3, @submissions.size
  end

  test "a sentence holding an opt-out word is an ordinary text" do
    [ "stop texting my wife", "end of day", "Cancel my 3pm", "quit it, I'm kidding" ].each { text it }

    assert_not @agent.reload.texts_stopped?(MOBILE)
    assert_equal 4, @submissions.size
  end

  test "after QUIT her answers to that number aren't texted back" do
    sent = texts_back
    text "Quit!"
    text "Can you move my dentist to Friday?", id: 803
    run_ends(803, "Done.")

    assert_equal [ ENGLISH_STOP ], sent.select { it["method"] == "sendSMS" }.map { it["message"] }
  end

  test "STOP within a sentence, or START from a number that never stopped, is an ordinary text" do
    text "Please stop by the office"
    text "START"

    assert_equal 2, @submissions.size
    assert_not @agent.reload.texts_stopped?(MOBILE)
  end


  test "HELP, INFO and AIDE are answered in one GSM-7 SMS, in the word's language, with the support address" do
    [ *Agent::IncomingText::HELPED.values, Agent::IncomingText::OWNERS_HELPED ].each do |words|
      reply = Agent::IncomingText.fill(words, name: "Robin")
      assert reply.each_char.all? { DurableAssistants::Voipms::GSM7.include?(it) }, "plain GSM-7: #{reply}"
      assert DurableAssistants::Voipms.sms?(reply), "one SMS: #{reply}"
    end
  end

  test "HELP and AIDE name the install, as it is called" do
    sent = texts_back
    with_setting(:app, :name, "Office Helper") do
      text "help", from: "2125550100"
      text "aide", from: "2125550101"
    end

    english, french = sent.select { it["method"] == "sendSMS" }.map { it["message"] }
    assert_match(/\AOffice Helper: texts from an assistant at /, english)
    assert_match(/\AOffice Helper : Ici /, french)
  end

  test "HELP from the confirmed phone of someone she works for says she is their assistant, and how often she texts" do
    sent = texts_back
    text "Help"

    assert_equal [ "Office: texts from your assistant at localhost. Help: support@example.com. " \
      "Msg frequency varies. Msg & data rates may apply. Reply STOP to opt out." ], sent.select { it["method"] == "sendSMS" }.map { it["message"] }
    assert_empty @submissions

    text "Aide", id: 802
    assert_match(/\AOffice : Ici /, sent.select { it["method"] == "sendSMS" }.last["message"], "AIDE stays in French")
  end

  test "HELP from anyone else says she is someone's assistant, without how often" do
    sent = texts_back
    text "HELP", from: "2125550100"

    assert_equal [ "Office: texts from an assistant at localhost, for someone you deal with. " \
      "Help: support@example.com. Msg & data rates may apply. Reply STOP to opt out." ], sent.select { it["method"] == "sendSMS" }.map { it["message"] }
  end

  %w[ HELP INFO AIDE ].each do |word|
    test "#{word} alone, from any number, gets one text saying who she is and where help is, and reaches no thread" do
      sent = texts_back
      text "#{word.downcase}?", from: "2125550100"

      helped = sent.select { it["method"] == "sendSMS" }.map { it["message"] }
      assert_equal [ Agent::IncomingText.fill(Agent::IncomingText::HELPED.fetch(word), name: @agent.name) ], helped
      assert_match "support@example.com", helped.sole
      assert_empty @submissions
      assert_not @agent.reload.texts_stopped?("2125550100")
    end
  end

  test "HELP after STOP is still answered, and the number stays stopped" do
    sent = texts_back
    text "STOP"
    text "HELP"

    assert_equal 2, sent.count { it["method"] == "sendSMS" }
    assert @agent.reload.texts_stopped?(MOBILE)
    assert_empty @submissions
  end

  test "a HELP another worker already claimed gets no second reply" do
    sent = texts_back
    @agent.received_texts.create!(sms_id: "904")
    text "HELP", id: 904

    assert_equal 0, sent.count { it["method"] == "sendSMS" }
    assert_empty @submissions
  end

  test "voip.ms calling back twice for one HELP gets one reply" do
    sent = texts_back
    text "HELP", id: 900
    callback 900

    assert_equal 1, sent.count { it["method"] == "sendSMS" }
    assert_empty @submissions
  end

  test "one voip.ms id reaching two agents' numbers gets a HELP reply from each" do
    sent = texts_back
    kims = create_user(name: "Kim").agents.sole.tap { it.update!(phone_number: "6475550124") }
    create_conversation(kims, durable_id: "13")
    text "HELP", id: 903
    @received.clear
    text "HELP", to: "6475550124", id: 903

    assert_equal %w[ 6475550123 6475550124 ], sent.select { it["method"] == "sendSMS" }.map { it["did"] }.sort
  end

  test "two HELP texts from one number, each its own text a minute apart, get a reply each" do
    sent = texts_back
    text "HELP", id: 901
    travel ReceivedText::COPY_WINDOW + 1.second
    text "HELP", id: 902

    assert_equal 2, sent.count { it["method"] == "sendSMS" }
  end

  test "a sentence holding HELP is an ordinary text" do
    text "help me with my calendar"

    assert_equal 1, @submissions.size
  end

  # Only voip.ms's own listing vouches for the sender (Conversation#owners_text): a callback's words could name any number.
  test "EXPORT from the owner's cell starts her export once voip.ms lists it; in a callback's words alone it is a text for her thread" do
    sent = texts_back
    perform_enqueued_jobs(only: [ ApprovalTextReplyJob, TextReceiveJob ]) do
      get text_webhook_path(TOKEN, id: 9101, message: "EXPORT", from: MOBILE, to: @agent.phone_number)
    end

    assert_empty enqueued_jobs.select { it["job_class"] == "WorkspaceExportJob" }
    assert_equal 1, @submissions.size, "not read back: her thread's"

    travel ReceivedText::COPY_WINDOW + 1.second # its own text, not a copy of the first
    text "EXPORT"

    assert_equal 1, enqueued_jobs.count { it["job_class"] == "WorkspaceExportJob" }
    assert_equal 1, @submissions.size, "read back: her export, not a message"
    assert_equal 1, sent.count { it["method"] == "sendSMS" && it["message"].include?("your export is on its way") }
  end

  test "UNSTOP from a stopped number turns texts back on, as START does" do
    sent = texts_back
    text "STOP"
    text "unstop"

    assert_not @agent.reload.texts_stopped?(MOBILE)
    assert_equal [ ENGLISH_STOP, *STARTED ], sent.select { it["method"] == "sendSMS" }.map { it["message"] }
    assert_empty @submissions
  end

  test "UNSTOP from a number that never stopped is an ordinary text" do
    text "UNSTOP"

    assert_equal 1, @submissions.size
  end

  test "a text to a number no agent has reports an error, logs a warning without numbers or body, and sends nothing back" do
    sent = texts_back
    reported = []
    subscriber = Struct.new(:events) do
      def report(error, handled:, severity:, context:, source: nil)
        events << { error: error, handled: handled, severity: severity, context: context }
      end
    end.new(reported)
    log = StringIO.new
    capture = ActiveSupport::Logger.new(log)
    capture.formatter = ->(severity, _, _, msg) { "#{severity}: #{msg}\n" }

    Rails.error.subscribe(subscriber)
    Rails.logger.broadcast_to(capture)

    spare = "4165550188"
    sender = "2125550177"
    secret_body = "Private message about passport 994411"
    text secret_body, from: sender, to: spare, id: 7123
    # A job's own line names its random id, and one once ended in the sender's last four: that is no leak.
    Rails.logger.info("Performing TextReceiveJob (Job ID: 13372bf1-0ec2-4205-b850-3185e8620177) from Test")

    assert_empty @submissions
    assert_empty sent.select { it["method"].in?(%w[ sendSMS sendMMS ]) }, "nothing is texted back to the sender"

    assert_equal 1, reported.size, "expected one error report for a spare number"
    entry = reported.sole
    assert_kind_of Agent::IncomingText::UnassignedNumber, entry[:error]
    assert_equal true, entry[:handled]
    assert_equal :warning, entry[:severity]
    assert_equal({ sms_id: "7123", to_last_four: "0188" }, entry[:context].except(:rails, :controller, :job))

    warn_lines = log.string.lines.grep(/\AWARN: .*7123/)
    assert_equal 1, warn_lines.size, "expected one warn-level log line, got:\n#{log.string}"
    assert_includes warn_lines.sole, "0188"

    emitted = without_uuids([ entry[:error].message, entry[:context].except(:rails, :controller, :job).inspect, log.string ].join("\n"))
    [ spare, "416555", sender, "212555", "0177", "Private", "passport", "994411" ].each do |leaked|
      refute_includes emitted, leaked, "must not leak #{leaked.inspect} into error event or log"
    end
  ensure
    Rails.error.unsubscribe(subscriber) if subscriber
    Rails.logger.stop_broadcasting_to(capture) if capture
  end

  test "a callback with the text's words lands them as they came" do
    perform_enqueued_jobs(only: [ ApprovalTextReplyJob, TextReceiveJob ]) do
      get text_webhook_path(TOKEN, id: 9001, message: "The callback's words", from: MOBILE, to: @agent.phone_number)
    end

    assert_equal "ok", response.body
    content = words(@submissions.sole["content"])
    assert_match(/\A\[Text from Robin\./, content, "from the person, named")
    assert_match "The callback's words", content
    assert_match Conversation::UNTRUSTED, content
  end

  test "the job queues only voip.ms's id, never the words or the number" do
    @received << listing(42, "Pick up the passports")
    perform_enqueued_jobs(only: ApprovalTextReplyJob) { get text_webhook_path(TOKEN, id: 42) }

    assert_enqueued_with(job: TextReceiveJob, args: [ "42" ])
    refute_includes enqueued_jobs.inspect, "passports"
    refute_includes enqueued_jobs.inspect, MOBILE
  end

  # Her run on a text ended in words and no text, so nothing went back:
  # the person heard nothing (the email twin is AgentsMailboxTest's).
  test "a member's text, answered in words and no text, is texted back once from her number, as standalone unnumbered SMS" do
    sent = texts_back
    text "Can you move my dentist to Friday?", id: 801
    assert_match "Your final answer is texted back to #{MOBILE} unless you use send_text", words(@submissions.sole["content"])
    answer = "Done: your dentist is now **Friday at 10**, and I put it on your calendar with a reminder the night before."

    run_ends(801, answer)
    run_ends(801, answer)

    texted = sent.select { it["method"].in?(%w[ sendSMS sendMMS ]) }
    assert_equal [ [ @agent.phone_number, MOBILE ] ], texted.map { it.values_at("did", "dst") }.uniq, "from her number, to the person"
    assert_equal [ [ "sendSMS", Message.plain_text(answer) ] ], texted.map { it.values_at("method", "message") },
      "once, however often the run's end is replayed"
  end

  test "an answer past one SMS is texted back whole as one MMS" do
    sent = texts_back
    text "Can you move my dentist to Friday?", id: 811
    answer = "Done: your dentist is now Friday at 10, and I put it on your calendar with a reminder the night before. " \
      "I also told the clinic, and they will text you a confirmation tomorrow morning."

    run_ends(811, answer)

    texted = sent.select { it["method"].start_with?("send") }
    assert_equal [ "sendMMS" ], texted.map { it["method"] }
    assert_equal [ answer ], texts_in(sent)
  end

  test "an answer back voip.ms refuses is sent again, until it takes it" do
    sent = texts_back({ status: "sms_failed" }, { status: "sms_failed" })
    text "Lunch?", id: 812

    run_ends(812, "Tuesday works.")

    assert_equal [ "Tuesday works." ] * 3, sent.select { it["method"] == "sendSMS" }.map { it["message"] }
  end

  test "an answer back voip.ms takes is never sent again" do
    sent = texts_back
    text "Lunch?", id: 813

    run_ends(813, "Tuesday works.")

    assert_equal 1, sent.count { it["method"] == "sendSMS" }
  end

  test "an answer back that may have gone is never sent again" do
    sent = texts_back(-> { raise Net::ReadTimeout })
    text "Lunch?", id: 814

    run_ends(814, "Tuesday works.")

    assert_equal 1, sent.count { it["method"] == "sendSMS" }
  end

  test "a contact the workspace routes to her is texted back; a stranger and a short code are not" do
    sent = texts_back
    @agent.workspace.contact_routes.create!(contact: "2125550100", agent: @agent)
    text "Lunch?", from: "2125550100", id: 802
    run_ends(802, "Tuesday works.")
    text "Lunch?", from: "4155550177", id: 803
    assert_match "ending your turn does not answer", words(@submissions.last["content"])
    run_ends(803, "A stranger asks about lunch.")
    text "Your code is 1234", from: "55555", id: 804
    run_ends(804, "Noted.")

    assert_equal [ [ "2125550100", "Tuesday works." ] ], sent.select { it["method"] == "sendSMS" }.map { it.values_at("dst", "message") }
  end

  test "nothing is texted back when she texted in the run herself" do
    sent = texts_back
    text "Lunch?", id: 805
    @conversation.invocations.create!(task_id: "t1", call_id: "c1", tool_name: "send_text", digest: "d1")
    run_ends(805, "Sent.")

    assert_empty sent.select { it["method"].in?(%w[ sendSMS sendMMS ]) }
  end

  # Another agent's number routed to her would answer her answer, and she
  # its, for ever, each text paid for.
  test "another agent's number, even one routed to her, is never texted back" do
    sent = texts_back
    other = create_user(name: "Sam").agents.sole
    other.update!(phone_number: "2125550100")
    @agent.workspace.contact_routes.create!(contact: "2125550100", agent: @agent)
    text "Lunch?", from: "2125550100", id: 806
    run_ends(806, "Tuesday works.")

    assert_empty sent.select { it["method"].in?(%w[ sendSMS sendMMS ]) }
  end

  test "texts back count against send_text's twenty a day; at twenty, none goes" do
    sent = texts_back
    (Tool::SendText::DAILY_LIMIT - 1).times do
      @conversation.invocations.create!(task_id: "t#{it}", call_id: "c#{it}", tool_name: "send_text", digest: "d#{it}", state: "succeeded", created_at: 1.hour.ago)
    end
    text "Lunch?", id: 807
    run_ends(807, "Tuesday works.")
    text "Dinner?", id: 808
    run_ends(808, "Friday works.")

    assert_equal [ "Tuesday works." ], sent.select { it["method"] == "sendSMS" }.map { it["message"] }, "the twentieth goes; the twenty-first does not"
  end

  # Live, 5 Dec: voip.ms took 15 seconds to give one text back, and the text was lost.
  test "a text voip.ms is slow to give back is asked for again, and still reaches her thread" do
    @received << listing(1200, "Still on for lunch?")
    asked = 0
    stub_voipms do |form|
      raise Net::ReadTimeout if form["method"] == "getSMS" && (asked += 1) == 1
      listed = @received.select { it["id"] == form["sms"] }
      listed.any? ? { status: "success", sms: listed } : { status: "no_sms" }
    end
    callback 1200

    assert_match "Still on for lunch?", words(@submissions.sole["content"])
  end

  test "a text voip.ms never gives back is asked for five times, then logged by its id" do
    forms = stub_voipms { raise Net::ReadTimeout }
    Rails.logger.broadcast_to(capture = ActiveSupport::Logger.new(log = StringIO.new))
    callback 1300

    assert_equal 5, forms.count { it["method"] == "getSMS" && it["sms"] == "1300" }
    assert_match "Text 1300 didn't come through from voip.ms", log.string
    assert_empty @submissions
  ensure
    Rails.logger.stop_broadcasting_to(capture) if capture
  end

  # An MMS: the callback names its sender and number, not its words.
  test "a text voip.ms never gives back tells the owner of the number it went to, to ask the sender to resend" do
    install_push_settings
    subscribe(@user)
    theo = create_user(name: "Theo")
    theo.agents.sole.update!(phone_number: "6475550999")
    subscribe(theo, endpoint: "https://fcm.googleapis.com/fcm/send/synthetic-theo")
    forms = stub_voipms { raise Net::ReadTimeout }
    perform_enqueued_jobs(only: [ ApprovalTextReplyJob, TextReceiveJob ]) do
      get text_webhook_path(TOKEN, id: 1400, from: "2125550100", to: @agent.phone_number)
    end

    assert_equal 5, forms.count { it["method"] == "getSMS" && it["sms"] == "1400" }, "still read back by its id, and retried"
    person, notice = notices.sole
    assert_equal @user, person
    assert_equal "A text from 2125550100 didn't come through; ask them to resend.", notice[:body]
    assert_no_match(/\bagent\b|\bAI\b|\u2014/i, notice.values_at(:title, :body).join(" "))
    assert_empty @submissions
  end

  test "a text voip.ms never gives back, from a callback that names no number, tells no one" do
    install_push_settings
    subscribe(@user)
    stub_voipms { raise Net::ReadTimeout }
    callback 1500

    assert_empty notices
  end

  test "a callback with words whose readback times out across every try reports to Rails.error before falling back" do
    forms = stub_voipms { raise Net::ReadTimeout }
    report = assert_error_reported(DurableAssistants::Voipms::TimedOut) do
      perform_enqueued_jobs(only: [ ApprovalTextReplyJob, TextReceiveJob ]) do
        get text_webhook_path(TOKEN, id: 1600, from: MOBILE, to: @agent.phone_number, message: "Still arrives")
      end
    end

    reported_context = report.context.except(:rails, :controller, :job)
    assert report.handled
    assert_equal({ text_message_id: 1600 }, reported_context)
    refute_includes reported_context.inspect, "Still arrives"
    refute_includes reported_context.inspect, MOBILE
    refute_includes reported_context.inspect, @agent.phone_number
    assert_equal 5, forms.count { it["method"] == "getSMS" && it["sms"] == "1600" }
    assert_match "Still arrives", words(@submissions.sole["content"])
  end

  private
    def notices
      enqueued_jobs.select { it["job_class"] == "Push::DeliveryJob" }.map { ActiveJob::Arguments.deserialize(it["arguments"]) }
    end

    # voip.ms answering each send in turn with `answers`, then taking every one,
    # and listing the texts it was sent.
    def texts_back(*answers)
      stub_voipms do |form|
        listed = @received.select { it["id"] == form["sms"] }
        if form["method"].in?(%w[ sendSMS sendMMS ])
          answer = answers.shift || { status: "success", sms: 5001 }
          next answer.respond_to?(:call) ? answer.call : answer
        end
        form["method"] == "getSMS" && listed.any? ? { status: "success", sms: listed } : { status: "no_sms" }
      end
    end

    # Her run on a text ends with a reply: the thread takes it in, and the last frame settles the run.
    def run_ends(id, reply)
      @entry = @entry.to_i + 2
      stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [
        { id: "u-#{id}", entryId: @entry - 1, role: "user", content: "[Text]", requestId: "text:#{@agent.id}:#{id}" },
        { id: "a-#{id}", entryId: @entry, role: "assistant", content: reply } ], cursor: nil, more: false }.to_json)
      conversation = @conversation.reload
      conversation.receive_frame(seq: 1, busy: true, tail: reply, failure: nil)
      perform_enqueued_jobs { conversation.receive_frame(seq: 2, busy: false, tail: "", failure: nil) }
      conversation.receive_frame(seq: 3, busy: false, tail: "", failure: nil)
    end

    # The agent's computer a Sprite not yet started; voip.ms takes what is texted back.
    def sprite_starting
      @agent.computer&.destroy!
      @agent.create_computer!(provider: "sprites", state: "on")
      stub_voipms do |form|
        listed = @received.select { it["id"] == form["sms"] }
        next { status: "success", sms: 5001 } if form["method"] == "sendSMS"
        form["method"] == "getSMS" && listed.any? ? { status: "success", sms: listed } : { status: "no_sms" }
      end
    end

    def text(body, from: MOBILE, to: @agent.phone_number, id: 1000 + @received.size)
      @received << listing(id, body, from:, to:)
      callback id
    end

    def callback(id)
      perform_enqueued_jobs(only: [ ApprovalTextReplyJob, TextReceiveJob ]) { get text_webhook_path(TOKEN, id: id) }
      assert_equal "ok", response.body
    end

    def listing(id, body, from: MOBILE, to: @agent.phone_number, at: Time.current)
      { "id" => id.to_s, "date" => at.utc.strftime("%Y-%m-%d %H:%M:%S"), "type" => "1", "did" => to, "contact" => from, "message" => body }
    end
end
