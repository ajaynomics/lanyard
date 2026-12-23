require "test_helper"
require_relative "../../test_helpers/agent_test_helper"
require_relative "../../test_helpers/voipms_test_helper"

# send_text from an agent on a Telnyx number (Agent#carrier): Telnyx's id for
# the text is kept on its dispatch, and a dispatch is looked up at Telnyx by
# that id (Telnyx.sent_id). Every request is a WebMock stub at a fictional number.
class Tool::SendTextTelnyxTest < ActiveSupport::TestCase
  include AgentTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  MESSAGES = "https://api.telnyx.com/v2/messages"

  setup do
    install_voipms_settings
    @previous_telnyx = Rails.application.config.x.telnyx.dup
    Rails.application.config.x.telnyx.merge!(api_key: "SyntheticTelnyxKeyForTests", pool: [ "6475550123" ])
    @maya = create_user(name: "Maya")
    @agent = @maya.agents.sole
    TelnyxNumber.create!(number: "6475550123", messaging_profile_id: "profile-6475550123", registered_at: Time.current)
    @agent.update!(phone_number: "6475550123")
    @conversation = create_conversation(@agent)
    texted_before(@agent, "4165550199") # not a stranger, so Always applies (Tool::SendText)
    @agent.permissions.create!(tool_name: "send_text", recipient: "", granted_by: @maya)
    @forms = stub_voipms
  end

  teardown do
    Rails.application.config.x.telnyx.replace(@previous_telnyx)
    remove_sidecar_settings
    remove_voipms_settings
  end

  test "a text from a Telnyx number goes through Telnyx, and its dispatch keeps Telnyx's id" do
    sent = stub_request(:post, MESSAGES).with(body: { from: "+16475550123", to: "+14165550199", text: "On my way." }.to_json)
      .to_return(status: 200, body: { data: { id: "40385f64-5717-4562-b3fc-2c963f66afa6" } }.to_json)

    outcome = run_call("c1", "to" => "4165550199", "body" => "On my way.")
    assert_equal({ sent: "4165550199", from: "6475550123", id: "40385f64-5717-4562-b3fc-2c963f66afa6" }, outcome[:result])
    dispatch = @conversation.invocations.find_by!(call_id: "c1").dispatch
    assert_equal [ "sent", "40385f64-5717-4562-b3fc-2c963f66afa6" ], [ dispatch.state, dispatch.provider_id ]
    assert_requested sent, times: 1
    assert_empty @forms, "voip.ms is never asked"
  end

  test "a dispatch is looked up at Telnyx by its id: found, listed nowhere, or not known" do
    dispatch = dispatch_for("out-1")
    stub_request(:get, "#{MESSAGES}/out-1").to_return(status: 200, body: { data: { id: "out-1" } }.to_json)
    assert_equal "out-1", Tool::SendText.find_dispatched(dispatch)

    stub_request(:get, "#{MESSAGES}/out-1").to_return(status: 404, body: { errors: [ { code: "10005" } ] }.to_json)
    assert_nil Tool::SendText.find_dispatched(dispatch)

    stub_request(:get, "#{MESSAGES}/out-1").to_return(status: 502, body: "")
    assert_raises(Dispatch::LookupFailed) { Tool::SendText.find_dispatched(dispatch) }
    assert_empty @forms
  end

  test "a text Telnyx may have taken with no id back can't be asked about: a person says whether it went" do
    stub_request(:post, MESSAGES).to_raise(Net::ReadTimeout)
    outcome = run_call("c1", "to" => "4165550199", "body" => "On my way.")
    assert_equal "4165550199", outcome[:result][:unknown]
    dispatch = @conversation.invocations.find_by!(call_id: "c1").dispatch
    assert_nil dispatch.provider_id

    assert_raises(Dispatch::Unaskable) { Tool::SendText.find_dispatched(dispatch) }
    assert_not_requested :get, /api\.telnyx\.com/
  end

  test "a voip.ms number's dispatch is still looked up at voip.ms, never Telnyx" do
    @agent.update!(phone_number: "4165550101")
    dispatch = dispatch_for("23434", sender: "4165550101")
    assert_nil Tool::SendText.find_dispatched(dispatch)
    assert_equal [ "getSMS" ], @forms.map { it["method"] }
    assert_not_requested :any, /api\.telnyx\.com/
  end

  # Telnyx takes at most Telnyx::TEXT_LIMIT characters a text, fewer than
  # voip.ms's MMS: a longer text from a Telnyx number is refused before it is
  # recorded or sent, with the number's own limit, and one at the limit goes.
  test "a Telnyx number's text goes at 1,600 characters and is refused at 1,601; a voip.ms number's still takes 2,048" do
    assert_includes Tool::SendText.description, DurableAssistants::Telnyx::TEXT_LIMIT.to_s
    assert_includes Tool::SendText.description, DurableAssistants::Voipms::TEXT_LIMIT.to_s
    sent = stub_request(:post, MESSAGES).to_return(status: 200, body: { data: { id: "out-1600" } }.to_json)

    outcome = run_call("long", "to" => "4165550199", "body" => "x" * 1601)
    assert outcome[:isError]
    assert_match "1600", outcome[:result][:error]
    assert_nil @conversation.invocations.find_by!(call_id: "long").dispatch, "refused before it is recorded"
    assert_not_requested sent

    outcome = run_call("fits", "to" => "4165550199", "body" => "y" * 1600)
    assert_equal "out-1600", outcome[:result][:id]
    assert_requested :post, MESSAGES, times: 1 do |request|
      JSON.parse(request.body)["text"] == "y" * 1600
    end

    @agent.update!(phone_number: "4165550101")
    outcome = run_call("mms", "to" => "4165550199", "body" => "z" * 2048)
    assert_equal 23434, outcome[:result][:id]
    assert_equal [ "z" * 2048 ], texts_in(@forms)
    assert_requested :post, MESSAGES, times: 1
  end

  test "a Telnyx dispatch names Telnyx in its words and repeat refusals, and a delivery_failed lookup is not confirmed as sent" do
    dispatch = dispatch_for("out-dlr")
    assert_equal "Telnyx", dispatch.words.provider
    assert_equal "the phone or Telnyx's message log", dispatch.words.log

    dispatch.confirm("out-dlr")
    outcome = run_call("repeat", "to" => "4165550199", "body" => "Hi")
    assert outcome[:isError]
    assert_includes outcome[:result][:error], "Telnyx id out-dlr"
    assert_not_includes outcome[:result][:error], "voip.ms"

    stub_request(:get, "#{MESSAGES}/out-dlr").to_return(status: 200,
      body: { data: { id: "out-dlr", to: [ { phone_number: "+14165550199", status: "delivery_failed" } ] } }.to_json)
    assert_nil Tool::SendText.find_dispatched(dispatch)
  end

  private
    def dispatch_for(provider_id, sender: @agent.phone_number)
      invocation = @conversation.invocations.create!(task_id: "7", call_id: "lost_#{provider_id}", tool_name: "send_text",
        arguments: { "to" => "4165550199", "body" => "Hi" }, digest: "d")
      Dispatch.record(invocation, tool_name: "send_text", sender:, provider_id:,
        fingerprint: Dispatch.fingerprint("send_text", sender, "4165550199", "Hi"))
    end

    def receive(arguments, call_id:)
      payload = invocation_payload(@conversation, tool: "send_text", arguments: arguments, call_id: call_id)
      Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: "send_text",
        arguments: arguments, digest: payload[:digest]).deep_symbolize_keys
    end

    def run_call(call_id, arguments)
      receive(arguments, call_id: call_id)
      perform_enqueued_jobs(only: InvocationCallJob)
      receive(arguments, call_id: call_id)
    end
end
