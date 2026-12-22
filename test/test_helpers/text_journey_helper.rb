require_relative "agent_test_helper"
require_relative "voipms_test_helper"

# A journey an owner makes by text alone. Her texts come in as voip.ms sends
# them: its SMS callback (GET /sms/:token), then each read back by its id from
# voip.ms's listing. What the app texts goes to voip.ms, stubbed, and is kept.
# The sidecar takes each submission, kept too; the agent's own tool calls
# arrive over HTTP as the sidecar makes them (POST /agent/invocations), and
# its run ends in the HTTP frames the sidecar sends (POST /agent/frames).
module TextJourneyHelper
  include AgentTestHelper, VoipmsTestHelper, ActiveJob::TestHelper

  TOKEN = "j" * 40
  CELL = "6045550199"
  NUMBER = "6475550123"

  def start_journey(self_serve: false, texts_agreed: true)
    install_sidecar_settings
    install_voipms_settings
    Rails.application.config.x.voipms.merge!(sms_token: TOKEN)
    @owner = create_user(name: "Owner", email: "owner@example.test")
    @agent = @owner.agents.sole
    if self_serve
      @agent.workspace.update!(self_serve: true, install_sign_in: true)
      # A self-serve owner has claimed a username by now (Authentication#start_session_for), so her agent has its address.
      @owner.update!(username: "owner")
    end
    # The install gives a self-serve agent its number (PhoneNumberOrder); written here as it would be.
    @agent.update_columns(phone_number: NUMBER)
    @conversation = create_conversation(@agent)
    ApprovalPhone.create!(user: @owner, agent: @agent, number: CELL, confirmed_at: Time.current, texts_agreed_at: (Time.current if texts_agreed))
    @listed, @submissions, @entry = [], [], 0
    @texts = stub_voipms do |form|
      next { status: "success", sms: 5000 + @texts.size } unless form["method"] == "getSMS"
      listed = @listed.select { it["id"] == form["sms"] }
      listed.any? ? { status: "success", sms: listed } : { status: "no_sms" }
    end
    stub_request(:post, "#{SIDECAR}/v1/conversations/12/submissions").to_return { |request|
      @submissions << JSON.parse(request.body)
      { status: 202, body: { id: @submissions.size, status: "queued" }.to_json } }
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    stub_request(:post, %r{\A#{SIDECAR}/v1/conversations/12/wake}).to_return(status: 202, body: "{}")
  end

  def end_journey
    remove_voipms_settings
    remove_sidecar_settings
  end

  # She texts her agent's number from her cell; every job it starts runs, a few rounds at most.
  def owner_texts(body)
    id = (9000 + @listed.size).to_s
    @listed << { "id" => id, "date" => Time.current.utc.strftime("%Y-%m-%d %H:%M:%S"), "type" => "1", "did" => NUMBER, "contact" => CELL, "message" => body }
    get text_webhook_path(TOKEN, id: id, from: CELL, to: NUMBER, message: body)
    assert_equal "ok", response.body
    settle_jobs
    id
  end

  # The agent calls a tool in the run her text started, over the sidecar's private HTTP callback.
  def agent_calls(tool, arguments, call_id: "c-#{tool}-#{@entry}")
    @conversation.reload
    payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
    post "http://127.0.0.1/agent/invocations", params: payload, headers: rails_bearer, as: :json
    assert_response :ok
    @last_invocation_response = response.parsed_body
    settle_jobs
    @conversation.invocations.find_by!(call_id: call_id)
  end

  # Her run on the text `id` (or the message sent as `request_id`) ends: in `reply`, or with no words and `failure`.
  def run_ends(id, reply = nil, failure: nil, request_id: "text:#{@agent.id}:#{id}")
    @entry += 2
    entries = [ { id: "u-#{id}", entryId: @entry - 1, role: "user", content: "[Message]", requestId: request_id } ]
    entries << { id: "a-#{id}", entryId: @entry, role: "assistant", content: reply } if reply
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: entries, cursor: nil, more: false }.to_json)
    conversation = @conversation.reload
    scope = { actorId: conversation.user_id.to_s, workspaceId: conversation.agent_id.to_s, conversationId: conversation.durable_id }
    post "http://127.0.0.1/agent/frames", params: scope.merge(seq: @entry * 10 + 1, busy: true, tail: reply.to_s, failure: nil), headers: rails_bearer, as: :json
    assert_response :no_content
    post "http://127.0.0.1/agent/frames", params: scope.merge(seq: @entry * 10 + 2, busy: false, tail: "", failure: failure), headers: rails_bearer, as: :json
    assert_response :no_content
    settle_jobs
  end

  def texts_to_owner = texts_in(@texts.select { it["dst"] == CELL && it["did"] == NUMBER })
  def texts_to(number) = texts_in(@texts.select { it["dst"] == number })

  # What reached her agent's thread: each submission's words.
  def thread_words = @submissions.map { Array(it["content"]).map { |part| part.is_a?(Hash) ? part["text"] : part }.join }

  private
    def settle_jobs
      5.times { perform_enqueued_jobs(except: Push::DeliveryJob) if enqueued_jobs.any? { it["job_class"] != "Push::DeliveryJob" } }
    end
end
