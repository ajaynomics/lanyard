require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/voipms_test_helper"

class Tool::PlaceCallTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper
  include ActiveJob::TestHelper

  TRIGGER = "http://10.0.0.9:8080/call".freeze
  TOKEN = "synthetic-trigger-token-0123".freeze
  # A US number (New York's 212; 555-0100 to 0199 are fictional): a self-serve call needs a rate for its country.
  NUMBER = "12125550123".freeze
  PURPOSE = "Ask them to hold the order until six.".freeze
  # The agent's own voip.ms number, and the line its calls go out on: that number, country code first.
  DID = "6135550100".freeze
  LINE = "1#{DID}".freeze
  # A workspace line (Workspace#phone_line) no call goes out on any more.
  WORKSPACE_LINE = "16135550177".freeze

  setup do
    @maya = create_user(name: "Maya")
    @agent = @maya.agents.sole
    @conversation = create_conversation(@agent)
    install_voipms_settings
    @agent.update!(phone_number: DID)
    @agent.workspace.update!(approval_policy: "everything")
    @voice = Rails.application.config.x.voice
    @previous_voice = @voice.dup
    @token_file = Tempfile.new("trigger-token").tap { it.write("#{TOKEN}\n"); it.close }
    @voice.merge!(enabled: true, agent_id: @agent.id.to_s, call_trigger_url: TRIGGER, call_trigger_token_file: @token_file.path)
  end

  teardown do
    Rails.application.config.x.app[:approvals] = @previous_approvals if defined?(@previous_approvals)
    @voice.replace(@previous_voice)
    @token_file.unlink
    remove_voipms_settings
  end

  # "calls should go through whichever provider controls the number, as that number".
  test "any agent with a voip.ms number of its own has it, not only the one bound to voice, and only with the trigger and its token set" do
    assert_includes tool_names(@agent), "place_call"

    other = @agent.workspace.agents.create!(user: @maya, name: "Robin", instructions: "Help.", model: @agent.model)
    @agent.workspace.update!(phone_line: WORKSPACE_LINE)
    assert_not_includes tool_names(other), "place_call", "no number of its own: never its workspace's line or another agent's number"
    other.update!(phone_number: "6135550199")
    assert_includes tool_names(other), "place_call"
    with_setting(:voipms, :password, nil) { assert_not_includes tool_names(@agent), "place_call", "without voip.ms" }
    with_setting(:voice, :agent_id, nil) { assert_includes tool_names(@agent), "place_call" }
    %i[ call_trigger_url call_trigger_token_file ].each do |key|
      with_setting(:voice, key, nil) { assert_not_includes tool_names(@agent), "place_call", "without #{key}" }
    end
    with_setting(:voice, :enabled, false) { assert_not_includes tool_names(@agent), "place_call" }
  end

  test "a client workspace never offers or runs the install voice tool (AiGateway)" do
    assert_includes tool_names(@agent), "place_call"
    trigger = stub_request(:post, TRIGGER).to_return(status: 202)
    with_setting(:gateway, :workspace_ids, [ @agent.workspace_id.to_s ]) do
      assert_not_includes tool_names(@agent.reload), "place_call"
      assert placed_call(NUMBER, call_id: "client")[:isError]
    end
    assert_not_requested trigger
  end

  test "an office, owner, assistant, or taken-over owner personal office with a saved gateway cannot place OpenAI voice calls even with gateway_only false" do
    trigger = stub_request(:post, TRIGGER).to_return(status: 202)
    [ @agent.workspace, @agent.workspace.owner, @agent ].each_with_index do |owner, index|
      cred = owner.credentials.create!(kind: "gateway", name: "Gateway",
        secret: { "key" => "gw-made-up-key-1234", "base_url" => "https://gateway.example.test" })
      assert_not @agent.workspace.reload.gateway_only?
      assert_not_includes tool_names(@agent.reload), "place_call", owner.class.name
      assert placed_call(NUMBER, call_id: "gw-#{index}")[:isError], owner.class.name
      cred.destroy!
    end

    shared = Workspace.make(name: "Client Desk", owner: @maya)
    shared.update!(approval_policy: "everything")
    @agent.update!(workspace: shared, taken_at: Time.current)
    @conversation.reload
    @maya.personal_workspace.credentials.create!(kind: "gateway", name: "Gateway",
      secret: { "key" => "gw-made-up-key-1234", "base_url" => "https://gateway.example.test" })
    assert_not shared.gateway_only?
    assert_not_includes tool_names(@agent.reload), "place_call"
    assert placed_call(NUMBER, call_id: "gw-taken")[:isError]
    assert_not_requested trigger
  end

  # Self-serve calling, outbound only: where the install has voice set up
  # (VOICE__ENABLED, the trigger and its token's file), a self-serve agent with a voip.ms number of its own has it,
  # as any agent does, and calls from that number alone.
  test "a self-serve workspace offers it where voice is set up, and calls from the agent's own number" do
    self_serve!(phone_line: WORKSPACE_LINE)
    @agent.reload
    @conversation.reload
    trigger = stub_request(:post, TRIGGER).with { |request| JSON.parse(request.body)["line"] == LINE }.to_return(status: 202)

    assert_includes tool_names(@agent), "place_call"
    assert_equal "connected", placed_call(call_id: "self-serve")[:result][:call]
    assert_requested trigger, times: 1
    assert_equal LINE, OutboundCall.sole.from_number
    with_setting(:voice, :enabled, false) { assert_not_includes tool_names(@agent), "place_call", "VOICE__ENABLED still gates it" }
  end

  test "a self-serve agent with no number of its own, or on a number its line can't call from, can't call" do
    trigger = stub_request(:post, TRIGGER).to_return(status: 202)
    self_serve!(phone_line: WORKSPACE_LINE)
    # Only the install's pool gives a self-serve agent a number (Agent::NUMBER_FROM_POOL), so set it as the pool would.
    @agent.update_column(:phone_number, nil)
    @conversation.reload
    assert_not_includes tool_names(@agent), "place_call", "never its workspace's line"
    assert placed_call(call_id: "no-number")[:isError]

    @agent.update_column(:phone_number, DID)
    @agent.workspace.update!(voipms_vault_entry: "Synthetic workspace voip.ms")
    @conversation.reload
    assert_not_includes tool_names(@agent), "place_call", "a DID on the workspace's own account is not one the gateway may call from"
    assert placed_call(call_id: "own-account")[:isError]

    assert_not_requested trigger
    assert_not OutboundCall.exists?
  end

  # The line is never the agent's to choose: the trigger gets the agent's own number, read afresh, whatever the
  # workspace's line or another agent's number is, so no self-serve call goes out on a line the install keeps
  # for itself (the gateway refuses those too, by its own list).
  test "a self-serve call never goes out on another agent's line or the workspace's" do
    self_serve!(phone_line: WORKSPACE_LINE)
    create_user(name: "Bo").agents.sole.update!(phone_number: "6135550199")
    @conversation.reload
    lines = []
    stub_request(:post, TRIGGER).with { |request| lines << JSON.parse(request.body)["line"] }.to_return(status: 202)

    placed_call(call_id: "own-line")
    assert_equal [ LINE ], lines
    assert_equal [ LINE ], OutboundCall.pluck(:from_number)
  end

  # The daily cap on new recipients that texts and email share counts calls too.
  test "a self-serve call to a new number counts against the daily cap on new recipients, as a text does" do
    self_serve!
    @conversation.reload
    trigger = stub_request(:post, TRIGGER).to_return(status: 202)

    with_setting(:app, :self_serve_daily_new_recipients, 1) do
      assert_equal "connected", placed_call(NUMBER, call_id: "first")[:result][:call]
      hang_up
      refused = placed_call("12125550124", call_id: "second")
      assert refused[:isError]
      assert_equal Workspace::OutboundContact::LIMIT_REACHED, refused[:result][:error]
      assert_equal "connected", placed_call(NUMBER, call_id: "again")[:result][:call], "a number already called is no new recipient"
    end
    assert_requested trigger, times: 2
    assert_equal 2, OutboundCall.count
  end

  # 120 outbound minutes a UTC month for each self-serve assistant: each call is granted what is
  # left, as max_seconds, which the bridge hangs up at; past them, refused until the 1st in the monthly limit's words.
  test "at 119 minutes a self-serve call is granted 60 seconds, sent as max_seconds and kept; at 120 it is refused" do
    self_serve!
    @conversation.reload
    granted = []
    trigger = stub_request(:post, TRIGGER).with { |request| granted << JSON.parse(request.body)["max_seconds"] }.to_return(status: 202)

    travel_to Time.utc(2026, 12, 20, 12) do
      called(minutes: 500, at: Time.utc(2026, 11, 30, 23), call_id: "last-month")
      called(minutes: 100, at: Time.utc(2026, 12, 2), call_id: "earlier")
      called(minutes: 19, at: Time.utc(2026, 12, 3), call_id: "nearly")
      assert_equal "connected", placed_call(call_id: "at-119")[:result][:call]
      assert_equal 60, granted.last
      assert_equal 60, call_for("at-119").max_seconds

      call_for("at-119").update!(transcript: lines(1), ended_at: Time.current)
      refused = placed_call(call_id: "at-120")
      assert refused[:isError]
      assert_equal Conversation::Failure.monthly_limit, refused[:result][:error]
      assert_requested trigger, times: 4
      assert_equal 4, OutboundCall.count, "the refused call made no row"
    end

    travel_to Time.utc(2027, 1, 1, 0, 1) do
      assert_equal "connected", placed_call(call_id: "new-month")[:result][:call]
      assert_equal 1200, granted.last, "a new month's call is granted 20 minutes, the most one call runs"
    end
  end

  # A call holds its grant until its transcript comes, so no two calls run past 120 minutes between them. Two at once
  # are refused as LineBusy (one call at a time on the install); a call lost past OutboundCall::WAIT frees the call slot,
  # but not its minutes, which may have been spent.
  test "a call whose transcript never came still holds its grant, and an ended call frees what it didn't use" do
    self_serve!
    granted = []
    stub_request(:post, TRIGGER).with { |request| granted << JSON.parse(request.body)["max_seconds"] }.to_return(status: 202)

    travel_to Time.utc(2026, 12, 20, 12) do
      called(minutes: 100, at: Time.current, call_id: "earlier")
      assert_equal [ 1200 ], granted, "a fresh assistant's call is granted 20 minutes (the gateway's most, 1..1200), not all 120"
      placed_call(call_id: "first")
      assert_equal [ 20 * 60 ], granted.drop(1), "the 20 minutes left go to the first call"
    end

    travel_to Time.utc(2026, 12, 20, 12) + OutboundCall::WAIT + 1.minute do
      refused = placed_call(call_id: "second")
      assert_equal Conversation::Failure.monthly_limit, refused[:result][:error], "the lost call still holds its 20 minutes"

      call_for("first").update!(transcript: lines(5), ended_at: Time.current)
      placed_call(call_id: "third")
      assert_equal 15 * 60, granted.last, "the first call used 5 of its 20 minutes; the other 15 are free again"
    end
    assert_equal [ 20 * 60, 15 * 60 ], OutboundCall.where.not(max_seconds: nil).order(:id).last(2).map(&:max_seconds)
  end

  # The gateway's trigger refuses a number on its do-not-dial list with 403 (Refused: do_not_dial) before the bridge is
  # told or anything is dialled (the bridge's trigger). The agent is told so in its own refusal, the
  # call is closed as not dialled: its grant goes back, and it holds neither the monthly minutes nor the call slot.
  test "a number the gateway never dials is refused as DoNotDial: not dialled, no minutes held, the call slot free" do
    self_serve!
    granted = []
    trigger = stub_request(:post, TRIGGER).with { |request| granted << JSON.parse(request.body)["max_seconds"] }
      .to_return({ status: 403, headers: { "Refused" => "do_not_dial" } }, { status: 202 })

    travel_to Time.utc(2026, 12, 20, 12) do
      refused = placed_call(call_id: "listed")
      assert refused[:isError]
      assert_equal "That number is on the do-not-call list. Don't try it again.", refused[:result][:error]
      assert_equal Tool::PlaceCall::DO_NOT_DIAL, refused[:result][:error]
      assert Tool::PlaceCall::DoNotDial < Tool::Refusal

      listed = call_for("listed")
      assert listed.ended_at, "closed, not under way"
      assert listed.failed?
      assert_equal 0, listed.max_seconds, "its grant goes back"
      assert_equal 0, listed.counted_seconds
      assert_not OutboundCall.under_way.exists?

      assert_equal "connected", placed_call("12125550124", call_id: "next")[:result][:call], "not LineBusy"
      assert_equal [ 1200, 1200 ], granted, "the refused call took none of the 120 minutes"
    end
    assert_requested trigger, times: 2
  end

  test "a self-serve call that dialled nothing gives its grant back" do
    self_serve!
    @conversation.reload
    granted = []
    stub_request(:post, TRIGGER).with { |request| granted << JSON.parse(request.body)["max_seconds"] }
      .to_return({ status: 202 }, { status: 503 }, { status: 202 })

    called(minutes: 110, at: Time.current, call_id: "earlier")
    assert_equal "failed", placed_call(call_id: "not-dialled")[:result][:call]
    assert_equal 0, call_for("not-dialled").max_seconds
    placed_call(call_id: "after")
    assert_equal [ 10 * 60, 10 * 60 ], granted.drop(1)
  end

  # Dispatch.record reserves a text's recipients with Workspace::OutboundContact.reserve; a call does the same,
  # under the same key, so a number already texted is no new recipient for a call.
  test "a self-serve call shares the daily cap and the number's key with a text" do
    self_serve!
    @conversation.reload
    trigger = stub_request(:post, TRIGGER).to_return(status: 202)

    with_setting(:app, :self_serve_daily_new_recipients, 1) do
      Workspace::OutboundContact.reserve(@agent.workspace, [ "(212) 555-0123" ]) # what a text to that number reserves
      assert_equal "connected", placed_call("+12125550123", call_id: "texted")[:result][:call]
      hang_up
      assert_equal Workspace::OutboundContact::LIMIT_REACHED, placed_call("12125550124", call_id: "new")[:result][:error]
    end
    assert_requested trigger, times: 1
    assert_equal 1, @agent.workspace.outbound_contacts.count
  end

  test "an agent outside a self-serve workspace has no monthly minutes cap, and its calls carry no max_seconds" do
    bodies = []
    trigger = stub_request(:post, TRIGGER).with { |request| bodies << JSON.parse(request.body) }.to_return(status: 202)
    called(minutes: 500, at: Time.current, call_id: "long")
    assert_equal "connected", placed_call(call_id: "after")[:result][:call]
    assert_requested trigger, times: 2
    assert bodies.none? { it.key?("max_seconds") }
    assert_equal [ nil, nil ], OutboundCall.pluck(:max_seconds)
  end

  # voip.ms bills in 6-second steps (CDR read 18 Dec): a call runs to its transcript's last line, whose `at` is
  # milliseconds from the call's start, rounded up to whole seconds and then to a step; one with a transcript is a
  # step at least, and none without one.
  test "a call's billed seconds run to its transcript's last line, in 6-second steps" do
    trigger = stub_request(:post, TRIGGER).to_return(status: 202)
    placed_call(call_id: "c1")
    call = OutboundCall.sole
    assert_equal 0, call.billed_seconds, "no transcript yet"
    { 0 => 6, 1 => 6, 5_999 => 6, 6_001 => 12, 59_999 => 60, 60_001 => 66 }.each do |at, seconds|
      call.update!(transcript: [ { "speaker" => "agent", "at" => 0, "words" => "Hello." }, { "speaker" => "other", "at" => at, "words" => "Bye." } ])
      assert_equal seconds, call.billed_seconds, "last line at #{at} ms"
    end
    assert_requested trigger, times: 1
  end

  # Rates are by the dialled number's country (config/voice.yml), and there is no default: a self-serve call to a
  # country with none, a US territory or another +1 country included, is refused before anything.
  test "a self-serve call is priced by the dialled number's country, and one to a country with no rate is refused" do
    assert_equal "US", OutboundCall.country("12125550123")
    assert_equal "CA", OutboundCall.country("14165550123")
    [ "442071838750", "18765550123", "17875550123", "18005550123", "4165550123" ].each { assert_nil OutboundCall.country(it), it }
    assert Tool::PlaceCall::NoRate < Tool::Refusal

    self_serve!
    @conversation.reload
    trigger = stub_request(:post, TRIGGER).to_return(status: 202)
    { "+442071838750" => "uk", "18765550123" => "jamaica", "17875550123" => "puerto-rico" }.each do |number, call_id|
      assert_equal Tool::PlaceCall::NO_RATE, placed_call(number, call_id: call_id)[:result][:error], number
    end
    assert_not_requested trigger
    assert_not OutboundCall.exists?
    assert_empty @agent.workspace.outbound_contacts

    assert_equal "connected", placed_call("+14165550123", call_id: "toronto")[:result][:call]
    hang_up
    @agent.workspace.update!(self_serve: false)
    @conversation.reload
    assert_equal "connected", placed_call("+442071838750", call_id: "ordinary")[:result][:call], "outside self-serve, no rate is needed"
  end

  # One call at a time in the install's single call slot: another while one is under way is
  # refused before anything is reserved or rung. Under way is OutboundCall's own: not ended, and placed within
  # OutboundCall::WAIT, the longest call; a call lost without ending holds the slot only that long.
  test "a call while another is under way is refused as LineBusy, before anything; one ended, or lost past WAIT, frees the call slot" do
    trigger = stub_request(:post, TRIGGER).to_return(status: 202)

    travel_to Time.utc(2026, 12, 20, 12) do
      assert_equal "connected", placed_call(call_id: "first")[:result][:call]
      busy = placed_call("12125550124", call_id: "second")
      assert busy[:isError]
      assert_equal Tool::PlaceCall::LINE_BUSY, busy[:result][:error]
      assert Tool::PlaceCall::LineBusy < Tool::Refusal
      assert_requested trigger, times: 1
      assert_equal 1, OutboundCall.count, "the refused call made no row"

      call_for("first").record(lines(1))
      assert call_for("first").ended_at, "its transcript ends it"
      assert_equal "connected", placed_call(call_id: "third")[:result][:call]
      assert_requested trigger, times: 2
    end

    # The third is lost: no transcript, never ended. It holds the slot until WAIT after it was placed, and no longer.
    travel_to Time.utc(2026, 12, 20, 12) + OutboundCall::WAIT - 1.minute do
      assert_equal Tool::PlaceCall::LINE_BUSY, placed_call(call_id: "within-wait")[:result][:error]
    end
    travel_to Time.utc(2026, 12, 20, 12) + OutboundCall::WAIT + 1.minute do
      assert_nil call_for("third").ended_at
      assert_equal "connected", placed_call(call_id: "after-wait")[:result][:call]
    end
    assert_requested trigger, times: 3
  end

  # The call slot is the install's, so a call in another workspace, from another agent's number, holds it too; the refusal names nothing of that call.
  test "a call under way in another workspace takes the call slot, and the refusal says nothing of it" do
    trigger = stub_request(:post, TRIGGER).to_return(status: 202)
    bo = create_user(name: "Bo").agents.sole
    bo.update!(phone_number: "6135550199")
    mine = @conversation
    @conversation = create_conversation(bo, durable_id: "13")
    bo.workspace.update!(approval_policy: "everything")
    @conversation.reload
    assert_equal "connected", placed_call(call_id: "bo")[:result][:call]

    @conversation = mine
    busy = placed_call(call_id: "maya")[:result][:error]
    assert_equal Tool::PlaceCall::LINE_BUSY, busy
    assert_no_match(/Bo|6135550199|#{Regexp.escape(PURPOSE)}/, busy)
    assert_requested trigger, times: 1
  end

  test "any number in international form is sent once, as digits in a JSON body, with no card" do
    { "+442071838750" => "442071838750", "15555550123" => "15555550123", "4155550123" => "4155550123", "+8613800138000" => "8613800138000" }.each do |number, digits|
      trigger = stub_request(:post, TRIGGER)
        .with(headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{TOKEN}" }) { |request| JSON.parse(request.body).values_at("number", "line", "purpose") == [ digits, LINE, PURPOSE ] }
        .to_return(status: 202)

      result = placed_call(number, call_id: number)[:result]
      assert_equal [ "connected", digits ], result.values_at(:call, :number), number
      assert_not_sent_again(trigger, number, number)
      hang_up
      WebMock.reset!
    end
  end

  test "anything but a number in international form is refused before any request" do
    trigger = stub_request(:post, TRIGGER)
    [ "0442071838750", "+0442071838750", "1555abc0123", "555012", "1234567890123456", "1555 555 0123", "15555550123;1",
      "1555-555-0123", "++15555550123", "15555550123\n", "" ].each_with_index do |number, index|
      outcome = receive({ "number" => number }, call_id: "bad#{index}")
      assert outcome[:isError], number.inspect
      assert_not Tool::PlaceCall::NUMBER.match?(number), number.inspect
      perform_enqueued_jobs(only: InvocationCallJob)
    end
    assert_not_requested trigger
  end

  # The number is checked where the call lands, but a card already waiting
  # (from before that check, or a row changed since) is drawn from its arguments
  # as they are, and the Watch decodes recipients only as strings.
  test "its card names the number as words, or no one, whatever its arguments hold" do
    @agent.workspace.update!(approval_policy: "others")
    receive({ "number" => NUMBER }, call_id: "p-card")
    invocation = @conversation.invocations.find_by!(call_id: "p-card")
    assert invocation.awaiting_person?

    { NUMBER => [ NUMBER ], NUMBER.to_i => [ NUMBER ], nil => [] }.each do |number, recipients|
      invocation.update_columns(arguments: invocation.arguments.merge("number" => number))
      assert_equal recipients, Invocation::Card.new(Invocation.find(invocation.id)).as_json[:recipients], number.inspect
    end
  end

  test "it reaches someone else: under the normal policy it asks first; where everything is approved, it goes straight to the job" do
    trigger = stub_request(:post, TRIGGER).to_return(status: 202)
    @agent.workspace.update!(approval_policy: "others")
    receive({ "number" => NUMBER }, call_id: "p-others")
    assert @conversation.invocations.find_by!(call_id: "p-others").awaiting_person?
    perform_enqueued_jobs(only: InvocationCallJob)
    assert_not_requested trigger

    @agent.workspace.update!(approval_policy: "everything")
    assert_equal "connected", placed_call(NUMBER, call_id: "p-everything")[:result][:call]
    hang_up
    @agent.workspace.update!(approval_policy: nil)
    with_setting(:app, :approvals, "everything") do
      assert_equal "connected", placed_call(NUMBER, call_id: "p-install")[:result][:call]
    end
    assert_requested trigger, times: 2
  end

  test "the web side never reads the bearer: with no token file the call still goes to the job, which refuses, sending nothing" do
    trigger = stub_request(:post, TRIGGER)
    refused = "The call trigger's token file is missing, empty or unreadable, so no call was made."
    { "missing" => -> { File.delete(@token_file.path) if File.exist?(@token_file.path) }, "empty" => -> { File.write(@token_file.path, "\n") } }.each do |state, make|
      make.call
      outcome = placed_call(NUMBER, call_id: "c-#{state}")
      assert_equal refused, outcome[:result][:error], state
    end
    assert_not_requested trigger

    File.write(@token_file.path, "rotated-#{TOKEN}\n")
    approved = stub_request(:post, TRIGGER).with(headers: { "Authorization" => "Bearer rotated-#{TOKEN}" }).to_return(status: 202)
    assert_equal "connected", placed_call[:result][:call]
    assert_requested approved, times: 1
  end

  test "a token file emptied before the job runs refuses at call time, and sends nothing" do
    trigger = stub_request(:post, TRIGGER)
    assert_equal "waiting", receive({ "number" => NUMBER }, call_id: "c1")[:status]
    File.write(@token_file.path, "")
    outcome = run_call("c1")
    assert_equal "The call trigger's token file is missing, empty or unreadable, so no call was made.", outcome[:result][:error]
    assert_not_includes outcome.to_json, TOKEN
    assert_not_requested trigger
  end

  test "a call is claimed for the job role's calls queue, not run inline" do
    trigger = stub_request(:post, TRIGGER).to_return(status: 202)
    assert_enqueued_jobs(1, only: InvocationCallJob, queue: "calls") do
      assert_equal "waiting", receive({ "number" => NUMBER }, call_id: "c1")[:status]
    end
    assert @conversation.invocations.find_by!(call_id: "c1").running?
    assert_not_requested trigger
  end

  test "it posts once to the trigger with its bearer; a 202 is a connected call, and is not sent again" do
    trigger = stub_request(:post, TRIGGER).with(headers: { "Authorization" => "Bearer #{TOKEN}" }).to_return(status: 202)

    result = placed_call[:result]
    assert_equal [ "connected", NUMBER ], result.values_at(:call, :number)
    assert_equal "The gateway's phone system reports the call connected. No carrier reported that anyone came on the line: " \
      "the phone system can connect a call to itself, so whether a person heard you, or sound went both ways, is unknown. Not tried again.",
      result[:note]
    assert_not_sent_again(trigger)
  end

  test "a 409 is uncertain, since the phone may have rung, and is not sent again" do
    trigger = stub_request(:post, TRIGGER).to_return(status: 409)

    result = placed_call[:result]
    assert_equal "uncertain", result[:call]
    assert_equal "The gateway didn't connect the call: the line was busy, calls were closed, or it rang and nobody answered. " \
      "The phone may have rung, so whether the call reached anyone is unknown. Not tried again.", result[:note]
    assert_not_sent_again(trigger)
  end

  test "the trigger's own refusals before dialling fail, naming no body" do
    trigger = stub_request(:post, TRIGGER).to_return({ status: 401, body: "body-#{TOKEN}" }, { status: 400 }, { status: 404 }, { status: 405 }, { status: 413 })

    assert_equal({ call: "failed", number: NUMBER, note: "The gateway refused this install's token, so nothing was dialled. Not tried again." },
      placed_call(call_id: "c1")[:result])
    %w[ c2 c3 c4 c5 ].each do |call_id|
      result = placed_call(call_id: call_id)[:result]
      assert_equal "failed", result[:call], call_id
      assert_match(/\AThe gateway turned the request away \(HTTP \d+\) before dialling, so nothing was dialled\. Not tried again\.\z/, result[:note])
    end
    assert_requested trigger, times: 5
  end

  test "a 503 failed before the dial was asked for, so nothing was dialled" do
    trigger = stub_request(:post, TRIGGER).to_return(status: 503)

    assert_equal({ call: "failed", number: NUMBER, note: "The gateway couldn't reach its phone system before dialling, so nothing was dialled. Not tried again." },
      placed_call[:result])
    assert_not_sent_again(trigger)
  end

  test "a 504 after the dial was asked for is uncertain, with one POST and never another" do
    trigger = stub_request(:post, TRIGGER).to_return(status: 504)

    result = placed_call[:result]
    assert_equal "uncertain", result[:call]
    assert_equal "The gateway lost its phone system after asking it to dial. " \
      "The phone may have rung, so whether the call reached anyone is unknown. Not tried again.", result[:note]
    assert_not_sent_again(trigger)
  end

  test "a status the trigger doesn't document is uncertain and never sent again" do
    [ 500, 502, 418 ].each_with_index do |status, index|
      trigger = stub_request(:post, TRIGGER).to_return(status: status)

      result = placed_call(call_id: "u#{index}")[:result]
      assert_equal "uncertain", result[:call], status.to_s
      assert_match(/\AThe gateway answered HTTP #{status} after the request was sent\. The phone may have rung/, result[:note])
      assert_not_sent_again(trigger, "u#{index}")
      hang_up
      WebMock.reset!
    end
  end

  test "a call timed out or cut off after it was sent is uncertain, and neither the ledger nor its job sends it again" do
    [ Net::ReadTimeout, Errno::ECONNRESET, EOFError ].each_with_index do |problem, index|
      trigger = stub_request(:post, TRIGGER).to_raise(problem)

      result = nil
      # The phone may have rung, so its transcript, or the news that none came, is still awaited.
      assert_enqueued_jobs(1, only: OutboundCallReportJob) { result = placed_call(call_id: "c#{index}")[:result] }
      assert_equal "uncertain", result[:call], problem.name
      assert_nil OutboundCall.find_by!(invocation: @conversation.invocations.find_by!(call_id: "c#{index}")).ended_at, problem.name
      assert_match(/\AThe request was sent, then cut off or timed out \(\w+\)\. The phone may have rung/, result[:note])
      assert_not_sent_again(trigger, "c#{index}")
      hang_up
      WebMock.reset!
    end
  end

  test "a call carries its purpose and its own key to the gateway, and is tied to the call that asked for it" do
    stub_request(:post, TRIGGER).to_return(status: 202)

    result = placed_call[:result]
    placed = OutboundCall.sole
    assert_equal @conversation.invocations.find_by!(call_id: "c1"), placed.invocation
    assert_equal PURPOSE, placed.purpose
    assert_equal LINE, placed.from_number
    assert_requested(:post, TRIGGER, times: 1) { |request| JSON.parse(request.body) == { "number" => NUMBER, "line" => LINE, "purpose" => PURPOSE, "call" => placed.key } }
    assert_equal Tool::PlaceCall::TRANSCRIPT, result[:transcript]
    assert_enqueued_jobs 1, only: OutboundCallReportJob
    assert_nil placed.ended_at
  end

  # What the agent is told when it calls: a message left on voicemail is a result, never a pickup.
  test "the tool tells the agent a message left on voicemail is no failure, and that whether anyone heard it is unknown" do
    assert_match(/none of the other side's words has failed, unless it says you left your message on voicemail: /, Tool::PlaceCall::TRANSCRIPT)
    assert_match(/then whether anyone has heard it is unknown\.\z/, Tool::PlaceCall::TRANSCRIPT)
    assert_no_match(/picked up|answered/i, Tool::PlaceCall::TRANSCRIPT, "never that anyone picked up")
  end

  test "an answered call whose transcript never comes back is reported failed to its thread" do
    install_sidecar_settings
    stub_request(:post, TRIGGER).to_return(status: 202)
    report = stub_request(:post, "#{SIDECAR}/v1/conversations/12/phone-reports")
      .with { |request| JSON.parse(request.body)["content"].include?(OutboundCall::NO_TRANSCRIPT) }.to_return(body: { id: 7 }.to_json)
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil }.to_json)

    placed_call
    travel OutboundCall::WAIT + 1.minute
    perform_enqueued_jobs(only: OutboundCallReportJob)

    assert_equal OutboundCall::NO_TRANSCRIPT, OutboundCall.sole.failure
    assert_requested report, times: 1
  ensure
    remove_sidecar_settings
  end

  # The phone system connected the call to its own answering channel, no carrier
  # reported a pickup and the transcript came back empty, yet the agent said the carrier picked up. What it is told,
  # the tool's result and its thread's report, says neither.
  test "a call no carrier reported picked up, whose transcript comes back empty, is never told it was picked up or answered" do
    install_sidecar_settings
    stub_request(:post, TRIGGER).to_return(status: 202)
    posted = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/phone-reports").to_return do |request|
      posted << JSON.parse(request.body).fetch("content")
      { body: { id: 7 }.to_json }
    end
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil }.to_json)

    result = placed_call[:result]
    OutboundCall.sole.record([])
    perform_enqueued_jobs(only: OutboundCallReportJob)

    told = [ result.to_json, *posted ].join("\n")
    assert_equal 1, posted.size
    assert_equal "The call to #{NUMBER} failed. #{OutboundCall::NO_TRANSCRIPT} #{OutboundCall::NO_RECORDING}", posted.sole.split("\n\n", 2).last
    assert_no_match(/picked up|answered/i, told)
  ensure
    remove_sidecar_settings
  end

  test "a connected call whose transcript has the other side's words is told what was said, and still not that it was answered" do
    install_sidecar_settings
    stub_request(:post, TRIGGER).to_return(status: 202)
    posted = []
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/phone-reports").to_return do |request|
      posted << JSON.parse(request.body).fetch("content")
      { body: { id: 7 }.to_json }
    end
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil }.to_json)

    result = placed_call[:result]
    OutboundCall.sole.record([ { "speaker" => "agent", "at" => 0, "words" => "Hello, calling about Friday." },
      { "speaker" => "other", "at" => 2_000, "words" => "Friday works." } ], recording: "voice-bridge:c1.wav")
    perform_enqueued_jobs(only: OutboundCallReportJob)

    assert_equal [ "connected", Tool::PlaceCall::TRANSCRIPT ], result.values_at(:call, :transcript)
    assert_includes posted.sole, "The call to #{NUMBER} ended. Its transcript, both sides, times from the start:\n\n" \
      "[00:00] You: Hello, calling about Friday.\n[00:02] Them: Friday works."
    assert_no_match(/picked up|answered/i, result.to_json)
  ensure
    remove_sidecar_settings
  end

  # A line whose answered call the gateway hands to the install's voice agent
  # itself: the agent is on the call, so nothing comes back, and nothing failed.
  test "a call the gateway says brings no transcript waits for none, and its thread is never told it failed" do
    stub_request(:post, TRIGGER).to_return(status: 202, headers: { "Transcript" => "none" })
    report = stub_request(:post, %r{phone-reports})

    result = placed_call[:result]
    assert_equal "connected", result[:call]
    assert_nil result[:transcript]
    placed = OutboundCall.sole
    assert_not placed.failed?
    assert placed.ended_at
    assert placed.reported_at
    # The hour's give-up, scheduled before ringing, finds it ended and changes nothing.
    travel(OutboundCall::WAIT + 1.minute) { perform_enqueued_jobs(only: OutboundCallReportJob) }
    assert_not placed.reload.failed?
    assert_not_requested report
  end

  test "a call that dialled nothing waits for no transcript, and is closed with the tool's own note" do
    stub_request(:post, TRIGGER).to_return(status: 503)
    report = stub_request(:post, %r{phone-reports})

    placed_call
    placed = OutboundCall.sole
    assert placed.failed?
    assert placed.reported_at
    note = placed.failure
    travel(OutboundCall::WAIT + 1.minute) { perform_enqueued_jobs(only: OutboundCallReportJob) }
    assert_equal note, placed.reload.failure, "the tool's own note stands"
    assert_not_requested report
  end

  test "a call with no purpose is refused before any request" do
    trigger = stub_request(:post, TRIGGER)
    [ {}, { "purpose" => "" }, { "purpose" => "x" * 2_001 } ].each_with_index do |purpose, index|
      outcome = Invocation.receive(@conversation, **invocation_arguments({ "number" => NUMBER }.merge(purpose), "np#{index}"))
      assert outcome.deep_symbolize_keys[:isError], purpose.inspect
    end
    perform_enqueued_jobs(only: InvocationCallJob)
    assert_not_requested trigger
    assert_not OutboundCall.exists?
  end

  test "an agent with no number of its own can't call, though its workspace has a line" do
    trigger = stub_request(:post, TRIGGER).to_return(status: 202)
    @agent.update!(phone_number: nil)
    @agent.workspace.update!(phone_line: WORKSPACE_LINE)
    @conversation.reload

    assert_not_includes tool_names(@agent), "place_call"
    assert placed_call(call_id: "no-number")[:isError]
    assert_not_requested trigger
    assert_not OutboundCall.exists?
  end

  # A Telnyx number has no voice trunk yet (Telnyx.calls?): a call from it never goes out over voip.ms as that number.
  test "an agent on a Telnyx number can't call" do
    trigger = stub_request(:post, TRIGGER).to_return(status: 202)
    with_setting(:telnyx, :pool, [ DID ]) do
      assert_not_includes tool_names(@agent), "place_call"
      assert placed_call(call_id: "telnyx")[:isError]
    end
    assert_not_requested trigger
    assert_not OutboundCall.exists?
  end

  # The gateway dials only the install's own voip.ms numbers (its pilot account): a workspace on a voip.ms
  # account of its own texts through it, but its numbers never call through the install's trigger.
  test "an agent on its workspace's own voip.ms account can't call through the install's gateway" do
    trigger = stub_request(:post, TRIGGER).to_return(status: 202)
    receive({ "number" => NUMBER }, call_id: "own-account")
    tool = Tool::PlaceCall.new(@conversation.invocations.find_by!(call_id: "own-account"))
    @agent.workspace.update!(voipms_vault_entry: "Synthetic workspace voip.ms")
    @agent.reload
    @conversation.reload

    assert @agent.texts?, "it still texts through its own account"
    assert_not @agent.calls?
    assert_not_includes tool_names(@agent), "place_call"
    tool.agent.workspace.reload
    refused = assert_raises(Tool::Refusal) { tool.call(number: NUMBER, purpose: PURPOSE) }
    assert_equal "This assistant's phone number can't place calls yet, so no call was made.", refused.message
    assert_not_requested trigger
    assert_not OutboundCall.exists?
  end

  # Its number taken away, or moved to a carrier that can't call, after the job's check: the call itself refuses,
  # and never falls back to the workspace's line.
  test "the call itself refuses in plain words an agent with no number, or on a carrier that can't call" do
    trigger = stub_request(:post, TRIGGER).to_return(status: 202)
    receive({ "number" => NUMBER }, call_id: "c1")
    tool = Tool::PlaceCall.new(@conversation.invocations.find_by!(call_id: "c1"))
    @agent.workspace.update!(phone_line: WORKSPACE_LINE)
    assert_equal DID, tool.agent.phone_number, "the tool's own agent, loaded before the change: the call reads the number afresh"

    @agent.update_column(:phone_number, nil)
    refused = assert_raises(Tool::Refusal) { tool.call(number: NUMBER, purpose: PURPOSE) }
    assert_equal "This assistant has no phone number of its own, so no call was made.", refused.message

    @agent.update_column(:phone_number, DID)
    with_setting(:telnyx, :pool, [ DID ]) do
      refused = assert_raises(Tool::Refusal) { tool.call(number: NUMBER, purpose: PURPOSE) }
      assert_equal "This assistant's phone number can't place calls yet, so no call was made.", refused.message
    end
    assert_not_requested trigger
    assert_not OutboundCall.exists?
  end

  test "an agent not bound to voice calls from its own number" do
    with_setting(:voice, :agent_id, create_user(name: "Bo").agents.sole.id.to_s) do
      trigger = stub_request(:post, TRIGGER).with { |request| JSON.parse(request.body)["line"] == LINE }.to_return(status: 202)

      assert_equal "connected", placed_call[:result][:call]
      assert_requested trigger, times: 1
    end
  end

  test "a call goes out from its own number, never its workspace's line or another agent's number" do
    @agent.workspace.update!(phone_line: WORKSPACE_LINE)
    create_user(name: "Bo").agents.sole.update!(phone_number: "6135550199")
    trigger = stub_request(:post, TRIGGER).with { |request| JSON.parse(request.body)["line"] == LINE }.to_return(status: 202)

    assert_equal "connected", placed_call[:result][:call]
    assert_requested trigger, times: 1
    assert_equal LINE, OutboundCall.sole.from_number
  end

  test "another agent in the same workspace calls from its own number, never this one's" do
    robin = @agent.workspace.agents.create!(user: @maya, name: "Robin", instructions: "Help.", model: @agent.model, phone_number: "6135550199")
    @conversation = create_conversation(robin, durable_id: "13")
    trigger = stub_request(:post, TRIGGER).with { |request| JSON.parse(request.body)["line"] == "16135550199" }.to_return(status: 202)

    assert_equal "connected", placed_call(call_id: "robin")[:result][:call]
    assert_requested trigger, times: 1
    assert_equal "16135550199", OutboundCall.sole.from_number
  end

  test "a number taken away after the call was asked for makes no call" do
    trigger = stub_request(:post, TRIGGER)
    assert_equal "waiting", receive({ "number" => NUMBER }, call_id: "c1")[:status]
    @agent.workspace.update!(phone_line: WORKSPACE_LINE)
    @agent.update!(phone_number: nil)

    assert run_call("c1")[:result][:error].present?
    assert_not_requested trigger
  end

  test "a line is one workspace's: no other can take it, and only digits in international form are a line" do
    @agent.workspace.update!(phone_line: WORKSPACE_LINE)
    other = create_user(name: "Bo").agents.sole.workspace
    assert_not other.update(phone_line: "+#{WORKSPACE_LINE}")
    assert other.errors[:phone_line].any?
    other.update!(phone_line: " +1 613 555 0199 ")
    assert_equal "16135550199", other.phone_line
    [ "0613555", "phone", "1" * 16 ].each { |line| assert_not other.update(phone_line: line), line }
  end

  test "a job lost after beginning the call never begins it again, and past RUN_LIMIT the call may or may not have happened" do
    trigger = stub_request(:post, TRIGGER).to_return(status: 202)
    receive({ "number" => NUMBER }, call_id: "c1")
    @conversation.invocations.find_by!(call_id: "c1").update!(started_at: Time.current)

    perform_enqueued_jobs(only: InvocationCallJob)
    travel Invocation::RUN_LIMIT + 1.minute
    outcome = receive({ "number" => NUMBER }, call_id: "c1")
    assert_equal "place_call: #{Invocation::LOST}", outcome[:result][:error]
    assert_not_requested trigger
  end

  # Row 49 (outbound call 23): a call the gateway never answered in time, whose
  # job ended without its result, never ended. Only a result scheduled the
  # hour's give-up, so the call stayed open, and its thread unheard, for good.
  test "a call whose job ends unexpectedly while the phone rings still ends after the hour, and its thread hears it failed, once" do
    install_sidecar_settings
    [ OpenSSL::SSL::SSLError.new("unexpected eof"), Class.new(Exception).new("worker killed") ].each_with_index do |problem, index|
      perform_enqueued_jobs
      clear_enqueued_jobs
      report = stub_request(:post, "#{SIDECAR}/v1/conversations/12/phone-reports").to_return(body: { id: 7 }.to_json)
      stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil }.to_json)
      stub_request(:post, TRIGGER).to_raise(problem)

      receive({ "number" => NUMBER }, call_id: "lost#{index}")
      begin
        run_call("lost#{index}")
      rescue Exception => escaped # rubocop:disable Lint/RescueException
        raise unless escaped.equal?(problem)
      end
      placed = OutboundCall.find_by!(invocation: @conversation.invocations.find_by!(call_id: "lost#{index}"))
      assert_nil placed.ended_at, problem.message

      travel OutboundCall::WAIT + 1.minute do
        perform_enqueued_jobs(only: OutboundCallReportJob)
      end
      assert placed.reload.ended_at, problem.message
      assert_equal OutboundCall::NO_TRANSCRIPT, placed.failure, problem.message
      assert_requested report, times: 1
      WebMock.reset_executed_requests!
    end
  ensure
    remove_sidecar_settings
  end

  private
    def tool_names(agent) = agent.reload.own_tools.map(&:tool_name)

    # A self-serve workspace may not approve everything (Workspace::ApprovalPolicy.choices_for), so the call would
    # wait on a card: the install allows every call instead (APP__APPROVALS=allow), which a self-serve workspace keeps.
    def self_serve!(**attributes)
      @previous_approvals = Rails.application.config.x.app[:approvals] unless defined?(@previous_approvals)
      Rails.application.config.x.app[:approvals] = "allow"
      @agent.workspace.update!(self_serve: true, **attributes)
      @agent.reload
      @conversation.reload
    end

    # A transcript whose last line starts in the call's last minute, so the call runs `minutes`.
    def lines(minutes)
      [ { "speaker" => "agent", "at" => 0, "words" => "Hello." }, { "speaker" => "other", "at" => (minutes * 60_000) - 1, "words" => "Bye." } ]
    end

    # A call already made, `minutes` long, as at `at`.
    def called(minutes:, at:, call_id:)
      placed_call(call_id: call_id)
      call_for(call_id).update!(transcript: lines(minutes), ended_at: at, created_at: at)
    end

    def call_for(call_id) = OutboundCall.find_by!(invocation: @conversation.invocations.find_by!(call_id: call_id))

    # Every call under way ends, so the install's single call slot is free for the next (Tool::PlaceCall::LineBusy).
    def hang_up = OutboundCall.where(ended_at: nil).update_all(ended_at: Time.current)

    # The job run again, and the sidecar asking again, send nothing more.
    def assert_not_sent_again(trigger, call_id = "c1", number = NUMBER)
      InvocationCallJob.perform_now(@conversation.invocations.find_by!(call_id: call_id))
      receive({ "number" => number }, call_id: call_id)
      perform_enqueued_jobs(only: InvocationCallJob)
      assert_requested trigger, times: 1
    end

    def placed_call(number = NUMBER, call_id: "c1")
      receive({ "number" => number }, call_id: call_id)
      run_call(call_id, number)
    end

    def run_call(call_id, number = NUMBER)
      perform_enqueued_jobs(only: InvocationCallJob)
      receive({ "number" => number }, call_id: call_id)
    end

    # Every call names its purpose unless a test says otherwise.
    def receive(arguments, call_id:)
      Invocation.receive(@conversation, **invocation_arguments({ "purpose" => PURPOSE }.merge(arguments), call_id)).deep_symbolize_keys
    end

    def invocation_arguments(arguments, call_id)
      payload = invocation_payload(@conversation, tool: "place_call", arguments: arguments, call_id: call_id)
      { task_id: payload[:taskId], call_id: call_id, tool: "place_call", arguments: arguments, digest: payload[:digest] }
    end
end
