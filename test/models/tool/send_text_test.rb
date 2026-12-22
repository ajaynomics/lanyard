require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/push_test_helper"
require_relative "../../test_helpers/voipms_test_helper"
require_relative "../../test_helpers/passbolt_test_helper"

class Tool::SendTextTest < ActiveSupport::TestCase
  include AgentTestHelper
  include PushTestHelper
  include VoipmsTestHelper
  include PassboltTestHelper
  include ActiveJob::TestHelper

  PILOT_PASSWORD = [ "synthetic", "pilot", "api", "password" ].join("-").freeze

  setup do
    install_voipms_settings
    @maya = create_user(name: "Maya")
    @agent = @maya.agents.sole
    @agent.update!(phone_number: "+1 (647) 555-0123")
    @conversation = create_conversation(@agent)
    texted_before(@agent, "4165550199") # not a stranger; Always and permissive policies apply (Tool::SendText)
    @forms = stub_voipms
  end

  teardown do
    remove_sidecar_settings
    remove_voipms_settings
    remove_fake_passbolt
  end

  test "an agent has it only with a number of its own, where the install has voip.ms, and knows its number" do
    assert_equal "6475550123", @agent.phone_number
    assert_includes tool_names, "send_text"
    assert_includes @agent.identity, "Your phone number is (647) 555-0123"

    with_setting(:voipms, :password, nil) { assert_not_includes tool_names, "send_text" }
    @agent.update!(phone_number: "")
    assert_nil @agent.phone_number
    assert_not_includes tool_names, "send_text"
    assert_not_includes @agent.identity, "phone"
  end

  test "a number is ten North American digits, and one agent's" do
    other = @maya.personal_workspace.agents.create!(user: @maya, name: "Robin", instructions: "Help.", model: @agent.model)
    assert_not other.update(phone_number: "6475550123")
    assert_includes other.errors[:phone_number], "is another agent’s"
    assert_not other.update(phone_number: "555-0123")
    assert_not other.update(phone_number: "+44 20 7946 0958")
    assert other.update(phone_number: "1-416-555-0199")
    assert_equal "4165550199", other.phone_number
  end

  test "each text waits for the person, then goes from the agent's own number" do
    assert_equal "waiting", receive({ "to" => "2895550188", "body" => "Your parcel is here." }, call_id: "c1")[:status]
    assert_empty @forms

    @conversation.invocations.find_by!(call_id: "c1").approve!(by: @maya, verbal_consent: true)
    outcome = run_call("c1", "to" => "2895550188", "body" => "Your parcel is here.")
    assert_equal({ sent: "2895550188", from: "6475550123", id: 23434 }, outcome[:result])
    assert_equal [ "6475550123", "2895550188", Agent::FirstTextConsent.confirmation_text(@agent) ], @forms.first.values_at("did", "dst", "message")
    assert_equal [ "6475550123", "2895550188", "Your parcel is here." ], @forms.last.values_at("did", "dst", "message")
  end

  # 10DLC: her first text to someone new requires owner-confirmed verbal consent and sends a
  # GSM-7 Brand+STOP+HELP confirmation first. Her later texts to it, and replies to anyone who texted her, don't.
  test "her first text to a number new to her sends a confirmation first; the next, and a reply, don't" do
    receive({ "to" => "2895550188", "body" => "Your parcel is here." }, call_id: "c1")
    @conversation.invocations.find_by!(call_id: "c1").approve!(by: @maya, verbal_consent: true)
    run_call("c1", "to" => "2895550188", "body" => "Your parcel is here.")

    receive({ "to" => "2895550188", "body" => "It's at the door." }, call_id: "c2")
    @conversation.invocations.find_by!(call_id: "c2").approve!(by: @maya)
    run_call("c2", "to" => "2895550188", "body" => "It's at the door.")
    assert_equal [ Agent::FirstTextConsent.confirmation_text(@agent), "Your parcel is here.", "It's at the door." ], texts_in(@forms)

    wrote_in("9055550177", "t9")
    @agent.permissions.create!(tool_name: "send_text", recipient: "9055550177", granted_by: @maya)
    run_call("c3", "to" => "9055550177", "body" => "On it.")
    assert_equal "On it.", texts_in(@forms).last, "it texted her first: a reply"
  end

  # The one gate (Agent#text): her owner didn't tick the texting box, so the agent starts no text to her cell;
  # its answer to a text she sent goes back by text, as before.
  test "to an owner who didn't tick the texting box, a text the agent starts is refused; its answer to her text goes" do
    ApprovalPhone.create!(user: @maya, agent: @agent, number: "6045550199", confirmed_at: Time.current)

    outcome = run_call("started", "to" => "6045550199", "body" => "Your parcel is here.")
    assert_equal "failed", @conversation.invocations.find_by!(call_id: "started").state, outcome.inspect
    assert_empty @forms

    wrote_in("6045550199", "t1")
    assert_equal "done", run_call("answer", "to" => "6045550199", "body" => "On it.")[:status]
    assert_equal [ "On it." ], texts_in(@forms)
  end

  test "a number that texted her STOP is refused before anyone is asked, until it texts START" do
    @agent.stop_texts("4165550199")
    outcome = run_call("c1", "to" => "4165550199", "body" => "Hi")
    assert outcome[:isError]
    assert_match "4165550199 texted STOP", outcome[:result][:error]
    assert_empty @forms

    @agent.start_texts("4165550199")
    assert_equal "waiting", receive({ "to" => "4165550199", "body" => "Hi" }, call_id: "c2")[:status]
  end

  test "the model can't choose the number it sends from" do
    outcome = receive({ "to" => "4165550199", "body" => "Hi", "did" => "9055550100" }, call_id: "c1")
    assert outcome[:isError]
    assert_match(/Invalid arguments/, outcome[:result][:error])
    assert_empty @forms
  end

  # She texts anyone, but to someone who never texted her only what her owner approved.
  test "a text to a number that never texted her waits, whatever Always, the workspace or the install allows" do
    @agent.permissions.create!(tool_name: "send_text", recipient: "2895550100", granted_by: @maya)
    @agent.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya)
    assert carded?("always", "to" => "2895550100", "body" => "Hi")
    assert_empty @conversation.invocations.find_by!(call_id: "always").always_choices, "no Always is offered for it"

    @agent.workspace.update!(approval_policy: "everything")
    assert carded?("workspace", "to" => "2895550100", "body" => "Hi")
    with_setting(:app, :approvals, "allow") { assert carded?("install", "to" => "9055550100", "body" => "Hi") }
    with_setting(:app, :approvals, "everything") { assert carded?("everything", "to" => "9055550100", "body" => "Hi") }
    assert_empty @forms
  end

  test "in her alarm's or a routine's turn, a text to a number that never texted her waits too, and nothing goes" do
    @agent.workspace.update!(approval_policy: "everything")
    install_sidecar_settings
    stub_sidecar_submissions
    @conversation.receive("Call the dentist.", from: "your own calendar and task lists", via: "Task alarm", request_id: "alarm:1", quiet_ok: true)
    assert carded?("alarm", "to" => "2895550100", "body" => "Your appointment is at 3.")
    @conversation.receive("Brief me.", from: "your schedule", via: "Routine", request_id: "routine:1", when_busy: "followUp", quiet_ok: true)
    assert carded?("routine", "to" => "2895550100", "body" => "Your brief.")
    assert_empty @forms
  end

  test "a text to a member's confirmed phone goes at once; a prior texter waits until allowed, and a caller stays a stranger" do
    ApprovalPhone.create!(user: @maya, agent: @agent, number: "6045550199", confirmed_at: Time.current, texts_agreed_at: Time.current)
    install_sidecar_settings
    stub_sidecar_submissions
    @conversation.receive("Hi, is this the dentist?", from: "2895550100", via: "Text", request_id: "text:#{@agent.id}:t1")
    @conversation.receive("Hi from a call.", from: "9055550100", via: "Phone call", request_id: "call:1")

    assert_equal "done", run_call("member", "to" => "6045550199", "body" => "On it.")[:status]
    assert carded?("texted-ask", "to" => "2895550100", "body" => "On it."), "a prior texter still waits until allowed"
    assert_equal %w[ recipient agent ], @conversation.invocations.find_by!(call_id: "texted-ask").always_choices

    @agent.workspace.update!(approval_policy: "everything")
    assert_equal "done", run_call("texted", "to" => "2895550100", "body" => "On it.")[:status]
    assert carded?("called", "to" => "9055550100", "body" => "On it."), "only a text makes a number one that texted her"
    assert_nil @conversation.submissions.find_by!(request_id: "call:1").context["sender"], "only a Text submission records sender"
    @conversation.submissions.create!(request_id: "call:2", input_digest: "d", payload_digest: "d", definition_digest: "d",
      context: { "channel" => "Phone call", "sender" => "9055550101" })
    assert_not @agent.texted_by?("9055550101"), "non-text request_id never counts as texted_by?"
    texted_before(@agent, "")
    assert_not @agent.texted_by?(""), "a blank number is no one who texted her"
    assert_equal %w[ 6045550199 2895550100 ], @forms.map { it["dst"] }

    @agent.update!(asks_every_text: true)
    assert carded?("member-asked", "to" => "6045550199", "body" => "On it.")
    @agent.update!(asks_every_text: false)
    assert_equal %w[ recipient agent ], @conversation.invocations.find_by!(call_id: "member-asked").always_choices,
      "a confirmed member phone is not a stranger"
  end

  test "a member's own number, not yet a confirmed phone, is no stranger: approving everything sends to it" do
    member_contact!(@agent.workspace, "9055550100")
    @agent.workspace.update!(approval_policy: "everything")

    assert_equal "done", run_call("member", "to" => "9055550100", "body" => "On it.")[:status]
    assert_equal %w[ 9055550100 ], @forms.map { it["dst"] }
  end

  test "allowed always with one number, texts to it go at once and others still wait" do
    @agent.permissions.create!(tool_name: "send_text", recipient: "4165550199", granted_by: @maya)
    run_call("c1", "to" => "4165550199", "body" => "Hi")
    assert_equal 1, @forms.size
    assert_equal "waiting", receive({ "to" => "9055550100", "body" => "Hi" }, call_id: "c2")[:status]
  end

  # Texting its person back (Agent::IncomingText): their own confirmed phone
  # gets the answer at once, so a forged text from it is answered to them.
  test "a text to a member's own confirmed phone goes at once; to another number, or a phone not yet confirmed, it waits" do
    phone = ApprovalPhone.create!(user: @maya, agent: @agent, number: "6045550199", confirmed_at: Time.current, texts_agreed_at: Time.current)
    run_call("c1", "to" => "6045550199", "body" => "On it.")
    assert_equal [ "6475550123", "6045550199", "On it." ], @forms.sole.values_at("did", "dst", "message")

    assert carded?("c2", "to" => "4165550199", "body" => "On it."), "a prior texter still waits without Always or a permissive policy"
    phone.update!(confirmed_at: nil)
    assert carded?("c3", "to" => "6045550199", "body" => "Still on it.")
    assert_equal 1, @forms.size
  end

  # A code a person texts reaches the agent whole, so send_text has no expects_code to ask for one.
  test "send_text takes no expects_code" do
    assert_not_includes Tool::SendText.schema["properties"].keys, "expects_code"
  end

  # Her owner texts from the cell on her membership, no confirmed approval
  # phone: the answer to that text goes back unasked, as an email's does.
  test "a reply to a text from her owner's own number goes at once; to a routed number or another number it waits" do
    @agent.workspace.memberships.find_by!(user: @maya).update!(phone_number: "4165550142")
    wrote_in("4165550142", "t1")
    assert_equal "done", run_call("own", "to" => "4165550142", "body" => "On it.")[:status]
    assert_equal [ "4165550142", "On it." ], @forms.sole.values_at("dst", "message")

    @agent.workspace.contact_routes.create!(contact: "9055550188", agent: @agent)
    wrote_in("9055550188", "t2")
    assert carded?("routed", "to" => "9055550188", "body" => "On it."), "a routed contact is no member"
    assert carded?("other", "to" => "2895550188", "body" => "On it.")
    assert_equal 1, @forms.size
  end


  # "No quiet hours!!!" Nothing waits for an hour of the day.
  test "at 05:00 where her self-serve owner is, a text she starts to him and her reply to his text both go at once" do
    @agent.workspace.update!(self_serve: true)
    @maya.take_time_zone("America/Toronto")
    @agent.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya)
    ApprovalPhone.create!(user: @maya, agent: @agent, number: "4165550142", confirmed_at: Time.current, texts_agreed_at: Time.current)
    travel_to Time.find_zone("America/Toronto").local(2026, 11, 17, 5, 0)

    assert_equal "done", run_call("first", "to" => "4165550142", "body" => "Your parcel is here.")[:status]
    @conversation.submissions.create!(request_id: "text:#{@agent.id}:t1", input_digest: "d", payload_digest: "d", definition_digest: "d",
      answer_back: { "via" => "Text", "to" => "4165550142", "read_back" => true })
    assert_equal "done", run_call("own", "to" => "4165550142", "body" => "On it.")[:status]
    assert_equal [ [ "4165550142", "Your parcel is here." ], [ "4165550142", "On it." ] ], @forms.map { it.values_at("dst", "message") }
  end

  test "the confirmed phone of someone outside the workspace waits, and so does the person's own when every text asks" do
    outsider = create_user(name: "Mallory")
    ApprovalPhone.create!(user: outsider, agent: outsider.agents.sole, number: "6045550111", confirmed_at: Time.current)
    assert_equal "waiting", receive({ "to" => "6045550111", "body" => "Hi" }, call_id: "c1")[:status]

    ApprovalPhone.create!(user: @maya, agent: @agent, number: "6045550199", confirmed_at: Time.current)
    @agent.update!(asks_every_text: true)
    assert_equal "waiting", receive({ "to" => "6045550199", "body" => "Hi" }, call_id: "c2")[:status]
    assert_empty @forms
  end

  test "past twenty a day it refuses, and the person hears once" do
    install_push_settings
    @maya.update!(email: "member@example.com")
    subscribe(@maya)
    @agent.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya)
    20.times { run_call("c#{it}", "to" => "4165550199", "body" => "Text #{it}") }
    assert_equal 20, @forms.size

    outcome = run_call("c20", "to" => "4165550199", "body" => "One more")
    assert outcome[:isError]
    assert_match(/You have sent 20 texts in the last 24 hours/, outcome[:result][:error])
    run_call("c21", "to" => "4165550199", "body" => "And another")
    assert_equal 20, @forms.size
    notices = enqueued_jobs.select { it["job_class"] == "Push::DeliveryJob" }
    assert_equal 1, notices.size, "one notice a day"
    assert_match(/reached 20 texts in a day/, notices.sole["arguments"].last["body"])
    assert_equal "texts", notices.sole["arguments"].last["kind"]

    travel 1.day + 1.minute do
      run_call("c22", "to" => "4165550199", "body" => "A new day")
      assert_equal 21, @forms.size
    end
  ensure
    remove_push_settings
  end

  test "her answers texted back count among the twenty" do
    @agent.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya)
    @conversation.submissions.create!(request_id: "text:1", input_digest: "d", payload_digest: "d", definition_digest: "d",
      answer_back: { "via" => "Text", "to" => "4165550199" }, answered_back_at: 1.hour.ago)
    19.times { run_call("c#{it}", "to" => "4165550199", "body" => "Text #{it}") }

    assert_match(/You have sent 20 texts/, run_call("c19", "to" => "4165550199", "body" => "One more")[:result][:error])
    assert_equal 19, @forms.size
  end

  test "voip.ms refusing fails the call with only the known code, and nothing is sent again" do
    stub_voipms(status: "sms_apply_regulations", reason: "synthetic-api-password")
    @agent.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya)
    outcome = run_call("c1", "to" => "4165550199", "body" => "Hi")
    assert_equal "voip.ms refused the request (HTTP 200; sms_apply_regulations)", outcome[:result][:error]
    travel(Invocation::RUN_LIMIT + 1.minute) { run_call("c1", "to" => "4165550199", "body" => "Hi") }
    assert_requested :post, /voip\.ms/, times: 1
  end

  test "a text with a long link past 160 goes whole as one MMS" do
    @agent.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya)
    body = "Your link: https://example.com/#{"a" * 150}"
    outcome = run_call("original", { "to" => "4165550199", "body" => body })

    assert_not outcome[:isError]
    assert_equal [ [ "sendMMS", body ] ], @forms.map { it.values_at("method", "message") }
  end

  test "a text that expands past TEXT_LIMIT is refused before anything goes" do
    @agent.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya)
    outcome = run_call("original", { "to" => "4165550199", "body" => "…" * 700 })

    assert outcome[:isError]
    assert_match "too long for a text", outcome.dig(:result, :error)
    assert_empty texts_in(@forms)
    assert @conversation.invocations.find_by!(call_id: "original").dispatch.not_sent?
  end

  test "an IP denial is a refused dispatch, not a retry or a delivery to check" do
    @agent.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya)
    requests = stub_voipms(status: "ip_not_enabled", detail: "private_provider_payload")
    arguments = { "to" => "4165550199", "body" => "Fixture text" }
    outcome = run_call("original", arguments)

    assert outcome[:isError]
    assert_equal "voip.ms refused the request (HTTP 200; ip_not_enabled)", outcome.dig(:result, :error)
    dispatch = @conversation.invocations.find_by!(call_id: "original").dispatch
    assert dispatch.not_sent?
    assert_not dispatch.check_before_resend?
    assert_nil dispatch.provider_id
    assert_equal outcome, run_call("original", arguments)
    assert_equal [ "sendSMS" ], requests.map { |request| request.fetch("method") }
  end

  { 522 => "<html>private_provider_payload</html>", 500 => '{"status":"success","sms":1234}' }.each do |code, body|
    test "HTTP #{code} fails the send and blocks another attempt pending a provider check" do
      @agent.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya)
      write = stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "sendSMS" }.to_return(status: code, body: body)
      read = stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "getSMS" }.to_return(body: '{"status":"no_sms"}')
      arguments = { "to" => "4165550199", "body" => "Your parcel is here." }
      outcome = run_call("original", arguments)
      assert outcome[:isError]
      assert_match(/HTTP #{code}.*Check voip\.ms's message log/, outcome.dig(:result, :error))
      assert_no_match(/private_provider_payload|1234/, outcome.dig(:result, :error))
      assert_nil outcome.dig(:result, :unknown)
      invocation = @conversation.invocations.find_by!(call_id: "original")
      assert invocation.failed?
      assert invocation.dispatch.check_before_resend?
      assert_equal outcome, run_call("original", arguments)
      travel(Dispatch::REPEAT_WITHIN + 1.minute) do
        DispatchCheckJob.perform_now(invocation.dispatch)
        retry_result = run_call("new-call", arguments)
        assert retry_result[:isError]
        assert_match(/Check voip\.ms's message log/, retry_result.dig(:result, :error))
      end
      assert_requested write, times: 1
      assert_not_requested read
    end
  end

  # A live case: voip.ms answered after the app gave up, and the texts went.
  test "a send voip.ms answers too late is looked up: found, it was sent, with its id" do
    @agent.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya)
    stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "sendSMS" }.to_raise(Net::ReadTimeout)
    stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "getSMS" }.to_return(body: { status: "success",
      sms: [ { id: "23999", date: Time.current.utc.strftime("%Y-%m-%d %H:%M:%S"), type: "0", did: "6475550123", contact: "4165550199", message: "Hi" } ] }.to_json)

    outcome = run_call("c1", "to" => "4165550199", "body" => "Hi")
    assert_equal({ sent: "4165550199", from: "6475550123", id: 23999 }, outcome[:result])
  end

  # Her first text to someone new is looked up by the message body it sent.
  test "a first text whose send voip.ms didn't confirm is found later as it went" do
    stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "sendSMS" }.to_raise(Net::ReadTimeout)
    listed = stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "getSMS" }.to_return(body: { status: "no_sms" }.to_json)
    assert_equal "2895550188", approved_call("c1", "to" => "2895550188", "body" => "Hi")[:result][:unknown]

    remove_request_stub(listed)
    stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "getSMS" }.to_return(body: { status: "success",
      sms: [ { id: "23999", date: Time.current.utc.strftime("%Y-%m-%d %H:%M:%S"), type: "0", did: "6475550123", contact: "2895550188",
               message: "Hi" } ] }.to_json)
    assert_equal 23999, Tool::SendText.find_dispatched(@conversation.invocations.find_by!(call_id: "c1").dispatch)
  end

  # The repeat guard looks for both forms (send_text.rb:73).
  test "the same words to the same new number again are refused after the first went" do
    approved_call("c1", "to" => "2895550188", "body" => "Hi")
    again = approved_call("c2", "to" => "2895550188", "body" => "Hi")
    assert again[:isError], again.inspect
    assert_match(/This same text went/, again.dig(:result, :error))
    assert_equal 2, texts_in(@forms).size
  end

  # A body up to TEXT_LIMIT fits with its separate first-text confirmation SMS; one character more is refused.
  test "a first text to someone new fits up to the limit; one character more is refused and nothing goes" do
    room = @agent.carrier::TEXT_LIMIT
    over = run_call("c1", "to" => "2895550188", "body" => "a" * (room + 1)) # refused before anyone is asked (#refusal)
    assert over[:isError], over.inspect
    assert_match(/#{@agent.carrier::TEXT_LIMIT}/, over.dig(:result, :error))
    assert_empty @forms

    approved_call("c2", "to" => "2895550188", "body" => "a" * room)
    assert_equal [ Agent::FirstTextConsent.confirmation_text(@agent), "a" * room ], texts_in(@forms)
    assert_equal @agent.carrier::TEXT_LIMIT, texts_in(@forms).last.length
  end

  # An opener past one SMS goes in one text with her words, so it takes from their room; the rest is refused
  # before anyone is asked, as a text past the limit is.
  test "a first text whose opener goes with it has the limit less the opener; one character more is refused and nothing goes" do
    @maya.update_columns(name: "Maria Fernanda Gonzalez")
    opener = Agent::FirstTextConsent.confirmation_text(@agent)
    room = @agent.carrier::TEXT_LIMIT - "#{opener}\n\n".length
    over = run_call("c1", "to" => "2895550188", "body" => "a" * (room + 1))
    assert over[:isError], over.inspect
    assert_match(/at most #{room} in one text/, over.dig(:result, :error))
    assert_empty @forms

    approved_call("c2", "to" => "2895550188", "body" => "a" * room)
    assert_equal [ "#{opener}\n\n#{"a" * room}" ], texts_in(@forms)
    assert_equal @agent.carrier::TEXT_LIMIT, texts_in(@forms).sole.length
  end

  # Only a first text gives the opener room; a later text to the same contact, and any text to someone
  # who texted her, keeps the whole limit, however long the customer's name.
  test "after a first text that took its opener's room, later texts keep the whole limit" do
    @maya.update_columns(name: "Maria Fernanda Gonzalez")
    room = @agent.carrier::TEXT_LIMIT
    approved_call("c1", "to" => "2895550188", "body" => "Hi")
    assert_equal 1, texts_in(@forms).size, "the first went with its opener, as one text"

    later = approved_call("c2", "to" => "2895550188", "body" => "a" * room)
    assert_not later[:isError], later.inspect
    assert_equal "a" * room, texts_in(@forms).last
    known = approved_call("c3", "to" => "4165550199", "body" => "b" * room)
    assert_not known[:isError], known.inspect
    assert_equal "b" * room, texts_in(@forms).last
  end

  # A first text that went with its opener in one text is looked up as it went (getMMS),
  # never by her words alone (getSMS).
  test "a first text that went with its opener in one text, unconfirmed, is found later as it went" do
    @maya.update_columns(name: "Maria Fernanda Gonzalez")
    joined = "#{Agent::FirstTextConsent.confirmation_text(@agent)}\n\nHi"
    stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "sendMMS" }.to_raise(Net::ReadTimeout)
    by_words = stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "getSMS" }.to_return(body: { status: "no_sms" }.to_json)
    listed = stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "getMMS" }.to_return(body: { status: "no_mms" }.to_json)
    assert_equal "2895550188", approved_call("c1", "to" => "2895550188", "body" => "Hi")[:result][:unknown]

    remove_request_stub(listed)
    stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "getMMS" }.to_return(body: { status: "success",
      mms: [ { id: "24001", date: Time.current.utc.strftime("%Y-%m-%d %H:%M:%S"), type: "0", did: "6475550123", contact: "2895550188",
               message: joined } ] }.to_json)
    assert_equal 24001, Tool::SendText.find_dispatched(@conversation.invocations.find_by!(call_id: "c1").dispatch)
    assert_not_requested by_words # it went as one MMS, opener first: looked for as that, never by her words alone
  end

  # Only a first text, which went with a person's word of verbal consent,
  # may have gone with its opener in one text. Any other is looked for once, by its words, whatever the opener.
  test "a text that wasn't a first one is looked for only by its words, however long the customer's name" do
    @maya.update_columns(name: "Maria Fernanda Gonzalez")
    @agent.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya)
    stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "sendSMS" }.to_raise(Net::ReadTimeout)
    asked = []
    stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"].start_with?("get") }.to_return do |request|
      asked << voipms_form(request)["method"]
      { body: { status: "no_#{asked.last.delete_prefix("get").downcase}" }.to_json }
    end
    assert_equal "4165550199", run_call("c1", "to" => "4165550199", "body" => "Hi")[:result][:unknown]
    asked.clear

    assert_nil Tool::SendText.find_dispatched(@conversation.invocations.find_by!(call_id: "c1").dispatch)
    assert_equal %w[ getSMS ], asked
  end

  # What the dispatch records, and what the check looks for, is the message body.
  test "the dispatch records the text as it went, and the check looks for only that" do
    stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "sendSMS" }.to_raise(Net::ReadTimeout)
    asked = []
    stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "getSMS" }.to_return do |request|
      asked << voipms_form(request)
      { body: { status: "no_sms" }.to_json }
    end
    approved_call("c1", "to" => "2895550188", "body" => "Hi")
    dispatch = @conversation.invocations.find_by!(call_id: "c1").dispatch
    assert_equal Dispatch.fingerprint("send_text", "6475550123", "2895550188", "Hi"), dispatch.fingerprint
    asked.clear
    assert_nil Tool::SendText.find_dispatched(dispatch)
    assert_equal 1, asked.size, "one lookup, for the text as it went"
  end

  test "a send voip.ms answers too late and doesn't list is unknown, not failed, and a replay of the call never sends it again" do
    @agent.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya)
    sends = stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "sendSMS" }.to_raise(Net::ReadTimeout)
    stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "getSMS" }.to_return(body: { status: "no_sms" }.to_json)

    outcome = run_call("c1", "to" => "4165550199", "body" => "Hi")
    assert_not outcome[:isError], outcome.inspect
    assert_equal "4165550199", outcome[:result][:unknown]
    assert_match(/may have gone.*Don't send it again/, outcome[:result][:note])
    assert_equal "succeeded", @conversation.invocations.find_by!(call_id: "c1").state, "counted against the day's texts, as one that went"

    assert_equal outcome, receive({ "to" => "4165550199", "body" => "Hi" }, call_id: "c1"), "a replay reads what was recorded"
    travel(Invocation::RUN_LIMIT + 1.minute) { run_call("c1", "to" => "4165550199", "body" => "Hi") }
    assert_requested sends, times: 1
  end

  test "a failed readback reports only safe reasons while the text stays unconfirmed" do
    @agent.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya)
    write = stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "sendSMS" }.to_raise(Net::WriteTimeout.new("private_send_payload"))
    read = stub_request(:post, /voip\.ms/).with { voipms_form(it)["method"] == "getSMS" }
      .to_return(body: { status: "invalid_credentials", detail: "private_readback_payload" }.to_json)
    arguments = { "to" => "4165550199", "body" => "Hi" }

    outcome = run_call("c1", arguments)
    assert_not outcome[:isError]
    assert_equal "4165550199", outcome.dig(:result, :unknown)
    assert_match(/may have gone.*Don't send it again/, outcome.dig(:result, :note))
    assert_equal "Delivery is unknown. Send: timed out sending the request. Readback: refused (HTTP 200; invalid_credentials).",
      outcome.dig(:result, :diagnostic)
    assert @conversation.invocations.find_by!(call_id: "c1").dispatch.checking?
    assert_equal outcome, receive(arguments, call_id: "c1")
    assert_requested write, times: 1
    assert_requested read, times: 1
  end

  # Lost only once its job began it (#238): a job still queued has sent nothing.
  test "a call lost while sending fails as lost when replayed, and is never sent again" do
    @agent.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya)
    assert_equal "waiting", receive({ "to" => "4165550199", "body" => "Hi" }, call_id: "c1")[:status], "claimed, its job not yet run"
    assert_equal "waiting", receive({ "to" => "4165550199", "body" => "Hi" }, call_id: "c1")[:status], "a replay meanwhile waits"
    @conversation.invocations.find_by!(call_id: "c1").update_columns(started_at: Time.current) # its job began, and its worker was killed
    travel(Invocation::RUN_LIMIT + 1.minute) do
      assert_equal "send_text: #{Invocation::LOST}", receive({ "to" => "4165550199", "body" => "Hi" }, call_id: "c1").dig(:result, :error)
    end
    perform_enqueued_jobs(only: InvocationCallJob)
    assert_empty @forms, "the job finds it no longer running"
  end

  # The live case (#86): voip.ms took a 172-character text, sent it as an MMS
  # and never answered in time; the call was recorded failed, and nothing but
  # a hand check of voip.ms's log showed it went.
  test "voip.ms takes a long text as MMS and hangs past the wait: the call says sent, with its id, and the agent's retry sends nothing" do
    @agent.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya)
    taken = voipms_taking_then_hanging
    body = "Your table for four is booked for 7:30 tonight. Ask for the window seat when you arrive, and call the front desk " \
      "if the train is late; they hold a table 15 minutes. See you"
    assert_equal 172, body.length

    outcome = run_call("c1", "to" => "4165550199", "body" => body)
    assert_equal [ "4165550199", 10863123 ], outcome[:result].values_at(:sent, :id), "sent, not failed, with its MMS id"
    dispatch = @conversation.invocations.find_by!(call_id: "c1").dispatch
    assert_equal [ "sent", "10863123" ], [ dispatch.state, dispatch.provider_id ], "its MMS id"

    retry_outcome = run_call("c2", "to" => "4165550199", "body" => body)
    assert retry_outcome[:isError]
    assert_match(/This same text went to 4165550199 at .* \(voip\.ms id 10863123\), so it wasn't sent again/, retry_outcome[:result][:error])
    assert_equal %w[ mms ], taken.map { it["kind"] }, "sent once, as one MMS"
    assert_equal [ body ], taken.map { it["message"] }

    travel(Dispatch::REPEAT_WITHIN + 1.minute) { run_call("c3", "to" => "4165550199", "body" => body) }
    assert_equal 2, taken.size, "the same words later are a new text"
  end

  test "a 172-character text goes as one whole MMS with no pause" do
    @agent.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya)
    body = "Your table for four is booked for 7:30 tonight. Ask for the window seat when you arrive, and call the front desk " \
      "if the train is late; they hold a table 15 minutes. See you"

    run_call("c1", "to" => "4165550199", "body" => body)
    assert_equal [ [ "sendMMS", body ] ], @forms.map { it.values_at("method", "message") }
    assert_empty @voipms_pauses
    assert @conversation.invocations.find_by!(call_id: "c1").dispatch.sent?
    assert_not_includes enqueued_jobs.inspect, "4165550199", "the queue holds no number"
  end

  test "the send is recorded, with its own key, before voip.ms is asked" do
    @agent.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya)
    recorded = nil
    stub_request(:post, /voip\.ms/).to_return do
      recorded = @conversation.invocations.find_by!(call_id: "c1").dispatch&.attributes&.slice("state", "sender", "tool_name", "key")
      { body: { status: "success", sms: 23434 }.to_json }
    end

    run_call("c1", "to" => "4165550199", "body" => "Hi")
    assert_equal %w[ pending 6475550123 send_text ], recorded&.values_at("state", "sender", "tool_name")
    assert_match(/\A\w{24}\z/, recorded["key"])
    dispatch = @conversation.invocations.find_by!(call_id: "c1").dispatch
    assert_equal [ "sent", "23434" ], [ dispatch.state, dispatch.provider_id ]
  end

  test "one voip.ms doesn't list yet is unknown with its key, a retry meanwhile sends nothing, and once listed the agent is told it went" do
    install_sidecar_settings
    told = stub_sidecar_submissions
    @agent.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya)
    taken = voipms_taking_then_hanging(listed_after: 3.minutes)

    outcome = run_call("c1", "to" => "4165550199", "body" => "On my way.")
    dispatch = @conversation.invocations.find_by!(call_id: "c1").dispatch
    assert_equal({ unknown: "4165550199", from: "6475550123", key: dispatch.key, note: Tool::SendText::UNCONFIRMED,
      diagnostic: "Delivery is unknown. Send: timed out waiting for a response. Readback: no matching text was listed." }, outcome[:result])
    assert dispatch.checking?

    retry_outcome = run_call("c2", "to" => "4165550199", "body" => "On my way.")
    assert_match(/may have gone and is still being checked \(key #{dispatch.key}\), so it wasn't sent again/, retry_outcome[:result][:error])

    travel(Dispatch::CHECK_AFTER + 1.second) { perform_enqueued_jobs(only: DispatchCheckJob, at: Time.current) }
    assert dispatch.reload.checking?, "not listed yet: checked again later"
    assert_empty told

    travel(10.minutes) do
      perform_enqueued_jobs(only: DispatchCheckJob, at: Time.current)
      perform_enqueued_jobs(only: DispatchReportJob)
    end
    assert_equal [ "sent", "10863123" ], [ dispatch.reload.state, dispatch.provider_id ]
    assert_match(/send_text .*On my way.*went after all: its id is 10863123\. Don't send it again/, told.sole["content"])
    assert_equal "dispatch:#{dispatch.id}", told.sole["requestId"]
    assert_equal 1, taken.size, "sent once"
  ensure
    remove_sidecar_settings
  end

  test "a call whose send was recorded is never sent again, even if its job runs twice" do
    @agent.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya)
    taken = voipms_taking_then_hanging(listed_after: 1.day)
    first = run_call("c1", "to" => "4165550199", "body" => "Hi")
    invocation = @conversation.invocations.find_by!(call_id: "c1")

    invocation.update_columns(state: "running", result: nil)
    invocation.call_outside
    assert_equal 1, taken.size
    assert_equal first[:result].except(:diagnostic), invocation.reload.result.deep_symbolize_keys,
      "the same key, still being checked; the wiped result no longer holds the original diagnostic"
  end

  # The live case's other half: had voip.ms listed the MMS with other words,
  # the hour's checks would have found nothing, and "not sent" would have
  # invited the agent to send it a second time.
  test "voip.ms never lists it: an hour on it is still unknown, the agent is told to ask a person, and its retry sends nothing" do
    install_sidecar_settings
    told = stub_sidecar_submissions
    @agent.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya)
    taken = voipms_taking_then_hanging(listed_after: 1.week)
    run_call("c1", "to" => "4165550199", "body" => "On my way.")
    dispatch = @conversation.invocations.find_by!(call_id: "c1").dispatch

    travel(Dispatch::NOT_LISTED_AFTER + 1.minute) do
      perform_enqueued_jobs(only: DispatchCheckJob, at: Time.current)
      perform_enqueued_jobs(only: DispatchReportJob)
    end
    assert dispatch.reload.unknown?, "still unknown, never not sent"
    assert_match(/still unknown: .*Don't send it again; ask your person/, told.sole["content"])

    travel(Dispatch::NOT_LISTED_AFTER + 2.hours) do
      retry_outcome = run_call("c2", "to" => "4165550199", "body" => "On my way.")
      assert_match(/may have gone and whether it did is still unknown \(key #{dispatch.key}\), so it wasn't sent again\. Ask your person/,
        retry_outcome[:result][:error])
    end
    assert_equal 1, taken.size, "sent once"
  ensure
    remove_sidecar_settings
  end

  # The real case (#227): one workspace's agent texts from a number on that
  # workspace's own voip.ms account, while the install's account is another
  # person's. The credential is read from the vault entry its owner named.
  test "an agent in a workspace with its own voip.ms account texts with it; one in a workspace with none, with the install's" do
    miles = pilot_agent
    [ @agent, miles ].each { it.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya) }

    run_call("c1", "to" => "4165550199", "body" => "From the install's.")
    run_call("c2", { "to" => "4165550199", "body" => "From Pilot's." }, create_conversation(miles))

    assert_equal [ [ "6475550123", "texts@example.com", "synthetic-api-password" ], [ "4165550100", "maya", PILOT_PASSWORD ] ],
      @forms.map { it.values_at("did", "api_username", "api_password") }
    assert_not_includes passbolt_calls, PILOT_PASSWORD, "never in the vault command's arguments"

    with_setting(:voipms, :password, nil) do
      assert_includes miles.reload.conversation.definition[:tools].pluck(:name), "send_text", "its own account needs none of the install's"
      assert_not_includes tool_names, "send_text"
    end
  end

  test "a send to voip.ms that times out is looked up, then and later, with the same account as the send" do
    miles = pilot_agent
    miles.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya)
    conversation = create_conversation(miles)
    taken = voipms_taking_then_hanging(listed_after: 3.minutes)

    run_call("c1", { "to" => "4165550199", "body" => "On my way." }, conversation)
    dispatch = conversation.invocations.find_by!(call_id: "c1").dispatch
    assert dispatch.checking?
    travel(10.minutes) { perform_enqueued_jobs(only: DispatchCheckJob, at: Time.current) }

    assert_equal [ "sent", "10863123" ], [ dispatch.reload.state, dispatch.provider_id ]
    assert_equal 1, taken.size
    asked = WebMock::RequestRegistry.instance.requested_signatures.hash.keys.map { voipms_form(it) }
    assert_equal [ [ "sendSMS", "maya", PILOT_PASSWORD ], [ "getSMS", "maya", PILOT_PASSWORD ] ],
      asked.map { it.values_at("method", "api_username", "api_password") }.uniq
  end

  test "a workspace's account its vault can't find is not sent, and the install's is not used instead" do
    miles = pilot_agent(entry: "Pilot voip.ms (gone)")
    miles.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya)

    outcome = run_call("c1", { "to" => "4165550199", "body" => "Hi" }, create_conversation(miles))
    assert outcome[:isError]
    assert_equal "Could not read the saved voip.ms sign-in. No request was sent.", outcome[:result][:error]
    assert_not_includes outcome[:result][:error], "(gone)"
    assert_empty @forms
  end

  test "a workspace's account saved with no address is not sent, and the install's is not used instead" do
    assert_refused_entry(uri: nil, saved_for: "no address")
  end

  test "a workspace's account saved for another site is not sent, and the install's is not used instead" do
    assert_refused_entry(uri: "https://voip.example.com", saved_for: "voip.example.com")
  end

  test "its account's sign-in is the app's to use, never the agent's to fill or list" do
    miles = pilot_agent
    assert miles.reserved_sign_in?("pilot VOIP.MS")
    assert_not @agent.reserved_sign_in?("Pilot voip.ms")
  end

  test "limit_reached refuses the send_text dispatch and tells the agent texts can't go until tomorrow" do
    @agent.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya)

    with_local_voipms({ status: "limit_reached" }) do |requests|
      outcome = run_call("c1", "to" => "4165550199", "body" => "On my way.")

      assert outcome[:isError]
      assert_includes outcome[:result][:error], "limit_reached"
      assert_includes outcome[:result][:error], "texts can't go until tomorrow"
      assert @conversation.invocations.find_by!(call_id: "c1").dispatch.not_sent?
      assert_equal 1, requests.size
    end
  end

  private

    # Whether the call waits on a card for the person.
    def carded?(call_id, arguments)
      receive(arguments, call_id: call_id)
      @conversation.invocations.find_by!(call_id: call_id).awaiting_person?
    end

    # A text that came in, as Conversation#receive keeps it, with where her answer goes back (Conversation::AnswerBack.to).
    def wrote_in(from, id)
      @conversation.submissions.create!(request_id: "text:#{@agent.id}:#{id}", input_digest: "d", payload_digest: "d", definition_digest: "d",
        context: { "channel" => "Text", "sender" => from }, answer_back: { "via" => "Text", "to" => from })
    end

    def tool_names = @agent.reload.conversation.definition[:tools].pluck(:name)

    # An agent with a number in Pilot, a shared workspace whose own voip.ms
    # account the vault holds under `entry`.
    def pilot_agent(entry: "Pilot voip.ms", uri: "https://voip.ms")
      install_fake_passbolt(name: "Pilot voip.ms", uri: uri, password: PILOT_PASSWORD)
      pilot = Workspace.make(name: "Pilot", owner: @maya)
      pilot.update!(voipms_vault_entry: entry)
      pilot.agents.create!(user: @maya, name: "Miles", instructions: "Help.", model: @agent.model, phone_number: "4165550100")
        .tap { texted_before(it, "4165550199") }
    end

    def assert_refused_entry(uri:, saved_for:)
      miles = pilot_agent(uri: uri)
      miles.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya)
      outcome = run_call("c1", { "to" => "4165550199", "body" => "Hi" }, create_conversation(miles))
      assert outcome[:isError]
      assert_equal "The saved sign-in is not for voip.ms. No request was sent.", outcome[:result][:error]
      assert_not_includes outcome[:result][:error], saved_for
      assert_not_includes outcome[:result][:error], "Pilot voip.ms"
      assert_empty @forms
    end

    def receive(arguments, call_id:, conversation: @conversation)
      payload = invocation_payload(conversation, tool: "send_text", arguments: arguments, call_id: call_id)
      Invocation.receive(conversation, task_id: payload[:taskId], call_id: call_id, tool: "send_text",
        arguments: arguments, digest: payload[:digest]).deep_symbolize_keys
    end

    # The messages the sidecar was asked to deliver to the thread.
    def stub_sidecar_submissions
      told = []
      stub_request(:post, %r{/v1/conversations/12/submissions}).to_return do |request|
        told << JSON.parse(request.body)
        { status: 202, body: { id: told.size, status: "queued" }.to_json }
      end
      told
    end

    # A text to someone new, approved by her person with verbal consent when required, then run.
    def approved_call(call_id, arguments)
      receive(arguments, call_id: call_id)
      invocation = @conversation.invocations.find_by!(call_id: call_id)
      invocation.approve!(by: @maya, verbal_consent: invocation.first_text_consent_needed?)
      run_call(call_id, arguments)
    end

    def run_call(call_id, arguments, conversation = @conversation)
      receive(arguments, call_id: call_id, conversation: conversation)
      perform_enqueued_jobs(only: InvocationCallJob)
      receive(arguments, call_id: call_id, conversation: conversation)
    end
end
