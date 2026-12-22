require "test_helper"
require "ed25519"
require_relative "../test_helpers/agent_test_helper"
require_relative "../test_helpers/voipms_test_helper"

# On a Telnyx number Telnyx itself answers its opt-out and opt-in words, blocks or
# unblocks the sender, and says so on the event it posts (payload.autoresponse_type
# STOP or START; developers.telnyx.com, Advanced Opt-In/Out Management). So there
# the app sends nothing for them and takes the agent's state from that field alone,
# never from matching the words itself: a word Telnyx didn't mark is an ordinary
# text. The state is the agent's own; another agent's is untouched. HELP, INFO and
# AIDE are still the app's to answer. On a voip.ms number the app answers every
# word itself, as before.
class TelnyxKeywordsTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  MESSAGES = "https://api.telnyx.com/v2/messages"
  CELL = "4165550123"

  setup do
    @signing_key = Ed25519::SigningKey.generate
    @previous = Rails.application.config.x.telnyx.dup
    Rails.application.config.x.telnyx.replace(public_key: Base64.strict_encode64(@signing_key.verify_key.to_bytes),
      api_key: "SyntheticTelnyxKeyForTests", pool: [ "8025550162" ])
    install_sidecar_settings
    install_voipms_settings
    @agent = create_user(name: "Robin").agents.sole
    TelnyxNumber.create!(number: "8025550162", messaging_profile_id: "profile-8025550162") # given by telnyx:profiles before any agent has it
    @agent.update!(phone_number: "8025550162")
    create_conversation(@agent)
    @submissions = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { |request|
      @submissions << JSON.parse(request.body)
      { status: 202, body: { id: 1, status: "queued" }.to_json } }
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/12/wake}).to_return(status: 202, body: "{}")
    @telnyx_sent = []
    stub_request(:post, MESSAGES).to_return { |request|
      @telnyx_sent << JSON.parse(request.body)["text"]
      { status: 200, body: { data: { id: "out-#{@telnyx_sent.size}" } }.to_json } }
    @forms = stub_voipms
  end

  teardown do
    Rails.application.config.x.telnyx.replace(@previous)
    remove_voipms_settings
    remove_sidecar_settings
  end

  test "a text Telnyx marked STOP stops texts from this agent to that cell, and the app sends nothing" do
    assert @agent.carrier == DurableAssistants::Telnyx, "the agent texts through Telnyx"
    [ "STOP", "quit.", "Arret" ].each_with_index do |word, index|
      cell = format("41655501%02d", index)
      receive_from_telnyx(word, from: cell, id: "in-#{index}", autoresponse: "STOP")

      assert @agent.reload.texts_stopped?(cell), "Telnyx's STOP on #{word.inspect} stops texts to #{cell}"
    end
    assert_empty @telnyx_sent, "Telnyx answered; the app sends nothing"
    assert_empty sent_by_voipms
    assert_empty @submissions, "no thread"
  end

  test "a text Telnyx marked START starts texts to a stopped cell again, and the app sends nothing" do
    [ "START", "unstop" ].each_with_index do |word, index|
      cell = format("41655502%02d", index)
      @agent.stop_texts(cell)
      receive_from_telnyx(word, from: cell, id: "in-#{index}", autoresponse: "START")

      assert_not @agent.reload.texts_stopped?(cell), "Telnyx's START on #{word.inspect} starts texts to #{cell} again"
    end
    assert_empty @telnyx_sent, "Telnyx answered; the app sends nothing"
    assert_empty sent_by_voipms
    assert_empty @submissions, "no thread"
  end

  # Telnyx answered it, so it is no message for her, though the app had no stop for that cell.
  test "a text Telnyx marked START from a cell that never stopped changes nothing, reaches no thread and gets nothing from the app" do
    receive_from_telnyx("START", from: CELL, id: "in-start", autoresponse: "START")

    assert_not @agent.reload.texts_stopped?(CELL)
    assert_empty @telnyx_sent
    assert_empty sent_by_voipms
    assert_empty @submissions, "Telnyx answered it; no thread"
  end

  test "on a Telnyx number a stop or start word Telnyx didn't mark changes nothing and gets no reply from the app" do
    @agent.stop_texts("4165550300")
    receive_from_telnyx("ARRET", from: CELL, id: "in-arret")
    receive_from_telnyx("STOP", from: "4165550301", id: "in-stop")
    receive_from_telnyx("START", from: "4165550300", id: "in-start")

    assert_not @agent.reload.texts_stopped?(CELL), "no autoresponse_type, no stop"
    assert_not @agent.texts_stopped?("4165550301")
    assert @agent.texts_stopped?("4165550300"), "no autoresponse_type, no start"
    assert_empty @telnyx_sent, "no keyword reply from the app on Telnyx"
    assert_equal 3, @submissions.size, "each is an ordinary text for her thread"
  end

  test "Telnyx's STOP to one agent's number stops only that agent's texts to the cell" do
    other = create_user(name: "Sam").agents.sole
    other.update!(phone_number: "8025550199")
    Rails.application.config.x.telnyx[:pool] = [ "8025550162", "8025550199" ]

    receive_from_telnyx("STOP", from: CELL, id: "in-1", autoresponse: "STOP")

    assert @agent.reload.texts_stopped?(CELL)
    assert_not other.reload.texts_stopped?(CELL), "the other agent's state is its own"
  end

  test "HELP, INFO and AIDE to a Telnyx number are still answered by the app, through Telnyx" do
    receive_from_telnyx("HELP", from: CELL, id: "in-help", autoresponse: "HELP")
    receive_from_telnyx("INFO", from: CELL, id: "in-info")
    receive_from_telnyx("AIDE", from: CELL, id: "in-aide")

    english = Agent::IncomingText.fill(Agent::IncomingText::ENGLISH_HELPED, name: @agent.name)
    assert_equal [ english, english, Agent::IncomingText.fill(Agent::IncomingText::FRENCH_HELPED, name: @agent.name) ], @telnyx_sent
    assert_empty @submissions
  end

  # A Telnyx number no agent has yet, held as a spare: its stops are kept on the spare for whoever takes it
  # (PhoneNumberOrder#hand_stops_to), from Telnyx's mark alone, as for an agent's.
  test "on a Telnyx spare, Telnyx's STOP and START are kept on the spare, and an unmarked word isn't" do
    Rails.application.config.x.telnyx[:pool] = [ "8025550162", "8025550177" ]
    spare = PhoneNumberOrder.create!(number: "8025550177", state: "spare", texts_stopped: [ "4165550400" ])

    deliver_to_spare("STOP", from: CELL, answered: "STOP")
    deliver_to_spare("START", from: "4165550400", answered: "START")
    assert_equal [ CELL ], spare.reload.texts_stopped, "Telnyx's marks are kept on the spare"

    assert_error_reported(Agent::IncomingText::UnassignedNumber) { deliver_to_spare("STOP", from: "4165550401") }
    assert_equal [ CELL ], spare.reload.texts_stopped, "a word Telnyx didn't mark changes nothing"
    assert_empty @telnyx_sent, "a spare texts no one"
  end

  test "on a voip.ms number the app still answers STOP, ARRET and START itself, in the filed words" do
    other = create_user(name: "Sam").agents.sole
    other.update!(phone_number: "6475550123")
    create_conversation(other, durable_id: "13")
    assert other.carrier == DurableAssistants::Voipms

    deliver_by_voipms(other, "STOP", from: "2125550100", id: 901)
    deliver_by_voipms(other, "ARRET", from: "2125550111", id: 902)
    deliver_by_voipms(other, "START", from: "2125550100", id: 903)

    assert_equal [ Agent::IncomingText.fill(Agent::IncomingText::ENGLISH_STOPPED), Agent::IncomingText.fill(Agent::IncomingText::FRENCH_STOPPED),
      *Agent::IncomingText::STARTED.map { Agent::IncomingText.fill(it) } ], sent_by_voipms.map { it["message"] }
    assert other.reload.texts_stopped?("2125550111")
    assert_not other.texts_stopped?("2125550100")
    assert_empty @telnyx_sent
  end

  private
    def receive_from_telnyx(text, from:, id:, autoresponse: nil)
      payload = { id:, text:, from: { phone_number: "+1#{from}" }, to: [ { phone_number: "+1#{@agent.phone_number}" } ] }
      payload[:autoresponse_type] = autoresponse if autoresponse
      body = { data: { event_type: "message.received", payload: } }.to_json
      at = Time.current.to_i.to_s
      perform_enqueued_jobs(only: [ ApprovalTextReplyJob, TextReceiveJob ]) do
        post "/telnyx/texts", params: body, headers: { "Content-Type" => "application/json",
          "Telnyx-Signature-Ed25519" => Base64.strict_encode64(@signing_key.sign("#{at}|#{body}")), "Telnyx-Timestamp" => at }
      end
      assert_response :ok
    end

    def deliver_by_voipms(agent, body, from:, id:)
      received = DurableAssistants::Voipms::Received.new(from:, to: agent.phone_number, body:, at: Time.current)
      Agent::IncomingText.new(id:, received:).deliver
    end

    def deliver_to_spare(body, from:, answered: nil)
      received = DurableAssistants::Voipms::Received.new(from:, to: "8025550177", body:, at: Time.current, **{ answered: }.compact)
      Agent::IncomingText.new(id: "spare-#{from}-#{body}", received:).deliver
    end

    def sent_by_voipms = @forms.select { it["method"] == "sendSMS" }
end
