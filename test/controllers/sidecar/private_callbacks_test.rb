require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# The sidecar's callbacks into Rails: bearer-token transport with RAILS_TOKEN,
# never the sidecar's own token, no CSRF, and deny by default.
class Sidecar::PrivateCallbacksTest < ActionDispatch::IntegrationTest
  include AgentTestHelper
  include ActiveJob::TestHelper
  include ActionCable::TestHelper

  setup do
    install_sidecar_settings
    @alice = create_user(name: "Alice", email: "operator@example.com")
    @agent = @alice.agents.sole
    @conversation = create_conversation(@agent)
  end
  teardown { remove_sidecar_settings }

  test "an access names exactly the user and agent asked about" do
    post "/agent/accesses", params: scope, headers: rails_bearer, as: :json

    assert_response :ok
    assert_equal({ "allowed" => true, "actorId" => @alice.id.to_s, "workspaceId" => @agent.id.to_s, "cwd" => @agent.workdir }, response.parsed_body)
  end

  test "voice verification requires the exact submission and checks its original member afresh" do
    speaker = create_user(name: "Speaker", email: "member@example.com")
    workspace = @agent.workspace
    member = workspace.memberships.create!(user: speaker, role: "member", phone_number: "4165550100")
    proof = voice_proof_for(member)
    check = ->(voice_proof, thread = @conversation) do
      post "/agent/accesses", params: scope.merge(conversationId: thread.durable_id, voiceProof: voice_proof, voiceSpeaker: true), headers: rails_bearer, as: :json
      assert_response :ok
      response.parsed_body
    end

    assert_equal({ "name" => "Speaker", "role" => "member" }, check.call(proof)["voiceSpeaker"])
    assert_equal({ "allowed" => false }, check.call(proof.merge(membershipId: workspace.owner_membership.id.to_s)))
    assert_equal({ "allowed" => false }, check.call(proof.merge(submissionDigest: "0" * 64)))
    assert_equal({ "allowed" => false }, check.call(proof.merge(submissionId: (proof.fetch(:submissionId).to_i + 1).to_s)))
    assert_equal({ "allowed" => false }, check.call(proof.merge(callerText: "fake")))
    assert_equal({ "allowed" => false }, check.call(nil))
    unrelated = @agent.conversations.create!(parent: @conversation, durable_id: "13", request_id: "r-13")
    assert_equal({ "allowed" => false }, check.call(proof, unrelated))

    post "/agent/accesses", params: scope.merge(conversationId: @conversation.durable_id, voiceProof: proof, voiceSpeaker: true), as: :json
    assert_response :unauthorized
    post "/agent/accesses", params: scope.merge(actorId: speaker.id.to_s, conversationId: @conversation.durable_id, voiceProof: proof, voiceSpeaker: true),
      headers: rails_bearer, as: :json
    assert_response :forbidden

    call = @agent.voice_calls.sole
    call.update!(outcome: "rejected")
    assert_equal({ "allowed" => false }, check.call(proof))
    call.update!(outcome: "accepted")
    call.post_call_report.destroy!
    assert_equal({ "allowed" => false }, check.call(proof))
    call.reload.create_post_call_report!(workspace_id: workspace.id, actor_id: @alice.id, matched_at_answer: true)
    assert_equal true, check.call(proof)["voiceVerified"]

    member.destroy!
    assert_equal({ "allowed" => false }, check.call(proof))
  end

  test "an opted-in verified owner is named without changing the access grant" do
    owner = @agent.workspace.owner_membership
    owner.update!(phone_number: "4165550101")
    payload = scope.merge(conversationId: @conversation.durable_id, voiceProof: voice_proof_for(owner))
    ordinary = { "allowed" => true, "actorId" => @alice.id.to_s, "workspaceId" => @agent.id.to_s, "cwd" => @agent.workdir }
    grant = ordinary.merge("voiceVerified" => true)

    post "/agent/accesses", params: payload.merge(voiceSpeaker: true), headers: rails_bearer, as: :json
    assert_response :ok
    assert_equal grant.merge("voiceSpeaker" => { "name" => "Alice", "role" => "owner" }), response.parsed_body

    [ {}, { voiceSpeaker: false }, { voiceSpeaker: "true" }, { voiceSpeaker: 1 } ].each do |selection|
      post "/agent/accesses", params: payload.merge(selection), headers: rails_bearer, as: :json
      assert_response :ok
      assert_equal grant, response.parsed_body
    end

    post "/agent/accesses?voiceSpeaker=true", params: payload, headers: rails_bearer, as: :json
    assert_response :ok
    assert_equal grant, response.parsed_body

    post "/agent/accesses", params: scope.merge(voiceSpeaker: true), headers: rails_bearer, as: :json
    assert_response :ok
    assert_equal ordinary, response.parsed_body
  end

  test "each voice access reads the current name and omits unusable names without invalidating the proof" do
    person = create_user(name: "Speaker", email: "member@example.com")
    member = @agent.workspace.memberships.create!(user: person, role: "member", phone_number: "4165550100")
    payload = scope.merge(conversationId: @conversation.durable_id, voiceProof: voice_proof_for(member), voiceSpeaker: true)

    check = ->(expected) do
      post "/agent/accesses", params: payload, headers: rails_bearer, as: :json
      assert_response :ok
      assert_equal true, response.parsed_body["voiceVerified"]
      assert_equal({ "name" => expected, "role" => "member" }, response.parsed_body["voiceSpeaker"])
    end

    [ [ "É" * 100, "É" * 100 ], [ "É" * 101, nil ], [ "", nil ], [ "　", nil ], [ "member@example.com", nil ],
      [ "Speaker Ⅳ", nil ], [ "+1 (416) 555-0100", nil ], [ "Line\nbreak", nil ], [ "Line\u2028break", nil ],
      [ "Paragraph\u2029break", nil ], [ "Hidden\u202Econtrol", nil ] ].each do |name, expected|
      # Old or imported rows may bypass the current name validation.
      person.update_column(:name, name)
      check.call(expected)
    end

    # The database can hold the encrypted envelope even when the name it decodes to is not valid UTF-8.
    name_type = User.type_for_attribute("name")
    sealed = ActiveRecord::Encryption::Encryptor.new.encrypt("\xFF", key_provider: name_type.key_provider)
    person.update_column(:name, sealed)
    assert_not person.reload.name.valid_encoding?
    check.call(nil)
  end

  test "a paused agent is refused, so the sidecar makes no tool call and no model request for it, until it is resumed" do
    @agent.pause
    post "/agent/accesses", params: scope, headers: rails_bearer, as: :json
    assert_response :ok
    assert_equal({ "allowed" => false, "paused" => true }, response.parsed_body)

    # Resumed, it runs while what it held is still being sent to it.
    @agent.resume
    assert @agent.reload.paused_at
    post "/agent/accesses", params: scope, headers: rails_bearer, as: :json
    assert_equal true, response.parsed_body["allowed"]
  end

  test "another person's agent is refused" do
    mallory = create_user(name: "Mallory")

    post "/agent/accesses", params: { actorId: mallory.id.to_s, workspaceId: @agent.id.to_s }, headers: rails_bearer, as: :json
    assert_response :forbidden

    post "/agent/accesses", params: { actorId: @alice.id.to_s, workspaceId: "999999" }, headers: rails_bearer, as: :json
    assert_response :forbidden
  end

  test "only RAILS_TOKEN authenticates the transport" do
    [ {}, rails_bearer("wrong-token-0123456789"), rails_bearer(SIDECAR_TOKEN) ].each do |headers|
      post "/agent/accesses", params: scope, headers: headers, as: :json
      assert_response :unauthorized
    end
  end

  # With Cloudflare Access gone they would face the internet; the sidecar calls
  # the web container directly, never through kamal-proxy or Cloudflare.
  test "the callbacks answer only inside the host, even to the right token" do
    post "/agent/accesses", params: scope, headers: rails_bearer, as: :json
    assert_response :ok

    [ { "X-Forwarded-For" => "203.0.113.9" }, { "Cf-Connecting-Ip" => "203.0.113.9" }, { "Cf-Ray" => "8a1b2c3d4e5f-YYZ" },
      { "X-Forwarded-Host" => "assistants.example" } ].each do |outside|
      %w[ accesses invocations frames syncs sign_ins cards files uploads helpers sprite_images errors ].each do |callback|
        post "/agent/#{callback}", params: scope, headers: rails_bearer.merge(outside), as: :json
        assert_response :not_found, "#{callback} #{outside.keys.sole}"
      end
    end

    host! "localhost" # APP__URL's
    post "/agent/accesses", params: scope, headers: rails_bearer, as: :json
    assert_response :not_found
  end

  test "blank or shared tokens refuse every callback" do
    install_sidecar_settings(rails_token: nil)
    post "/agent/accesses", params: scope, headers: { "Authorization" => "Bearer " }, as: :json
    assert_response :unauthorized

    install_sidecar_settings(rails_token: SIDECAR_TOKEN)
    post "/agent/accesses", params: scope, headers: rails_bearer(SIDECAR_TOKEN), as: :json
    assert_response :unauthorized
  end

  test "a tool call runs once, skipping CSRF because the transport is authenticated instead" do
    payload = invocation_payload(@conversation, tool: "remember_note", arguments: { "key" => "dentist", "body" => "Tuesday 3pm" })

    with_forgery_protection do
      2.times { post "/agent/invocations", params: payload, headers: rails_bearer, as: :json }
    end

    assert_response :ok
    assert_equal({ "status" => "done", "result" => { "key" => "dentist", "body" => "Tuesday 3pm" }, "isError" => false }, response.parsed_body)
    assert_equal 1, @conversation.invocations.count
    assert_equal "Tuesday 3pm", @agent.memory_lines.sole.body
  end

  test "a changed call under the same identity is a conflict and changes nothing" do
    post "/agent/invocations", params: invocation_payload(@conversation, tool: "remember_note", arguments: { "key" => "k", "body" => "first" }),
      headers: rails_bearer, as: :json
    post "/agent/invocations", params: invocation_payload(@conversation, tool: "remember_note", arguments: { "key" => "k", "body" => "second" }),
      headers: rails_bearer, as: :json

    assert_response :conflict
    assert_equal "first", @agent.memory_lines.sole.body
  end

  test "a forged digest is a conflict" do
    payload = invocation_payload(@conversation, tool: "current_time", arguments: {}).merge(digest: "0" * 64)
    post "/agent/invocations", params: payload, headers: rails_bearer, as: :json

    assert_response :conflict
    assert_empty @conversation.invocations
  end

  test "a call naming another person's conversation reaches nothing" do
    mallory = create_user(name: "Mallory")
    theirs = create_conversation(mallory.agents.sole, durable_id: "99")
    payload = invocation_payload(theirs, tool: "current_time", arguments: {}).merge(actorId: @alice.id.to_s, workspaceId: @agent.id.to_s)

    post "/agent/invocations", params: payload, headers: rails_bearer, as: :json

    assert_response :not_found
    assert_empty theirs.invocations
  end

  test "a frame reaches the conversation it names, within the agent it names" do
    post "/agent/frames", params: scope.merge(conversationId: "12", seq: 3, busy: true, tail: "Hel", failure: nil), headers: rails_bearer, as: :json

    assert_response :no_content
    assert_equal "running", @conversation.reload.status

    post "/agent/frames", params: scope.merge(conversationId: "404", seq: 4, busy: true, tail: "x"), headers: rails_bearer, as: :json
    assert_response :not_found
  end

  # A frame that says the run didn't move (only its waiting list changed) leaves the quiet clock as it was;
  # anything but true or false is read as not saying (Conversation#receive_frame).
  test "a frame's moved passes on only true or false" do
    @conversation.update!(stalled_at: 5.minutes.ago.change(usec: 0))
    [ false, "no", nil ].each_with_index do |moved, index|
      post "/agent/frames", params: scope.merge(conversationId: "12", seq: 30 + index, busy: true, tail: "", moved: moved), headers: rails_bearer, as: :json
      assert_response :no_content
      assert @conversation.reload.stalled_at, "moved: #{moved.inspect} leaves the clock" if index.zero?
    end
    assert_nil @conversation.reload.stalled_at, "one that doesn't say starts it over"
  end

  test "a frame's tool output reaches the page, a malformed call is dropped, and the last frame's totals are kept" do
    tools = [ { callId: "call_b", name: "bash", status: "running", output: "x" * 9_000 }, { callId: "bad id!", name: "bash" }, "junk" ]
    post "/agent/frames", params: scope.merge(conversationId: "12", seq: 5, busy: true, tail: "", tools: tools), headers: rails_bearer, as: :json
    assert_response :no_content

    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    post "/agent/frames", params: scope.merge(conversationId: "12", seq: 6, busy: false, tail: "", tools: [], failure: nil,
      usage: { input: 3, output: 4, cacheRead: 0, cacheWrite: 0, totalTokens: 7, cost: { estimatedTotal: nil, basis: "price_unavailable" } }),
      headers: rails_bearer, as: :json
    assert_response :no_content
    assert_equal({ "input" => 3, "output" => 4, "cacheRead" => 0, "cacheWrite" => 0, "totalTokens" => 7, "cost" => nil }, @conversation.reload.usage)
  end

  test "a frame passes on only what started a summary, and nothing it does not know" do
    streams = capture_turbo_stream_broadcasts(@conversation) do
      post "/agent/frames", params: scope.merge(conversationId: "12", seq: 7, busy: true, tail: "",
        compaction: { trigger: "manual", error: "provider words" }, compactionFailed: { trigger: "sideways" }), headers: rails_bearer, as: :json
    end

    assert_response :no_content
    live = streams.find { it["target"] == "live_conversation_#{@conversation.id}" }.to_html
    assert_includes live, "Summarizing earlier messages…"
    assert_not_includes live, "Couldn't summarize"
    assert_not_includes live, "provider words"
  end

  # H7: the agent's checklist (update_steps) shows while it works, each title as the agent wrote it, and goes when it ends.
  test "a working frame's steps show above the reply, bounded and whole; the frame that ends the run takes them away" do
    steps = [ { title: "Read the quote", status: "done" }, { title: "Use sk-ant-api03-FakeExample0000MadeUp1111", status: "in_progress" },
      { title: "Send it", status: "pending" }, { title: "Bad", status: "later" }, "junk", *Array.new(12) { { title: "More", status: "pending" } } ]
    streams = capture_turbo_stream_broadcasts(@conversation) do
      post "/agent/frames", params: scope.merge(conversationId: "12", seq: 30, busy: true, tail: "", steps: steps), headers: rails_bearer, as: :json
    end
    assert_response :no_content
    live = Nokogiri::HTML.fragment(streams.find { it["target"] == "live_conversation_#{@conversation.id}" }.to_html)
    items = live.css(".chat__steps li")
    assert_equal 12, items.size
    assert_equal [ "Read the quote", "Send it" ], [ items[0], items[2] ].map { it.text.squish.sub(/\A(Done|Doing|To do): /, "") }
    assert_equal %w[ done in_progress pending ], items.first(3).map { it["data-status"] }
    assert_equal "Use sk-ant-api03-FakeExample0000MadeUp1111", items[1].text.squish.delete_prefix("Doing: ")
    assert_no_match(/Bad/, live.css(".chat__steps").text)

    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    streams = capture_turbo_stream_broadcasts(@conversation) do
      post "/agent/frames", params: scope.merge(conversationId: "12", seq: 31, busy: false, tail: "", failure: nil, steps: steps), headers: rails_bearer, as: :json
    end
    assert_no_match(/chat__steps/, streams.map(&:to_html).join)
  end

  test "a failed summary's frame passes on a reason it knows, and drops one it does not" do
    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    [ [ "refused", "the model’s provider refused (safety filter)" ], [ "provider words", "Couldn't summarize earlier messages. Type /compact" ] ].each_with_index do |(reason, shown), index|
      streams = capture_turbo_stream_broadcasts(@conversation) do
        post "/agent/frames", params: scope.merge(conversationId: "12", seq: 20 + index, busy: false, tail: "", failure: nil,
          compactionFailed: { trigger: "threshold", reason: reason }), headers: rails_bearer, as: :json
      end

      assert_response :no_content
      live = streams.find { it["target"] == "live_conversation_#{@conversation.id}" }.to_html
      assert_includes live, shown
      assert_not_includes live, "provider words"
    end
  end

  test "a frame's waiting messages replace the list under the reply, and a malformed one is dropped" do
    queued = [ { id: "31", mode: "steer", text: "Rome, not Paris", pictures: 0 }, { id: "x", mode: "steer", text: "bad" }, { id: "32", mode: "reject", text: "bad" } ]
    streams = capture_turbo_stream_broadcasts(@conversation) do
      post "/agent/frames", params: scope.merge(conversationId: "12", seq: 8, busy: true, tail: "", queued: queued), headers: rails_bearer, as: :json
    end

    list = streams.find { it["target"] == "queued_conversation_#{@conversation.id}" }
    assert_equal "morph", list["method"]
    assert_includes list.to_html, "Rome, not Paris"
    assert_includes list.to_html, "Steering"
    assert_not_includes list.to_html, "bad"

    # A frame that does not carry the list leaves it as it is.
    streams = capture_turbo_stream_broadcasts(@conversation) do
      post "/agent/frames", params: scope.merge(conversationId: "12", seq: 9, busy: true, tail: "x"), headers: rails_bearer, as: :json
    end
    assert_nil streams.find { it["target"] == "queued_conversation_#{@conversation.id}" }
  end

  test "a sync ping pulls that conversation before it answers; a failed pull is left to a job" do
    entries = stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({}))
      .to_return(body: { entries: [ { id: "1", entryId: 1, role: "user", content: "Hello" } ], cursor: 1, more: false }.to_json)
    assert_no_enqueued_jobs do
      post "/agent/syncs", params: scope.merge(conversationId: "12"), headers: rails_bearer, as: :json
    end
    assert_response :no_content
    assert_requested entries
    assert_equal [ "Hello" ], @conversation.messages.pluck(:content)

    stub_request(:get, "#{SIDECAR}/v1/conversations/12/entries").with(query: hash_including({})).to_return(status: 503)
    assert_enqueued_with(job: ConversationSyncJob, args: [ @conversation ]) do
      post "/agent/syncs", params: scope.merge(conversationId: "12"), headers: rails_bearer, as: :json
    end
    assert_response :no_content
  end

  private
    def scope = { actorId: @alice.id.to_s, workspaceId: @agent.id.to_s }

    def voice_proof_for(member)
      call = @agent.voice_calls.create!(delivery_id: "voice-fixture", body_digest: "digest", outcome: "accepted",
        caller_assertion_digest: "fixture", matched_workspace_id: member.workspace_id, matched_membership_id: member.id)
      call.create_post_call_report!(workspace_id: member.workspace_id, actor_id: @alice.id, matched_at_answer: true)
      turn = Conversation::Submission.prepare(@conversation, "A fixture question", request_id: "phone-fixture", when_busy: "reject", voice_call: call)
      turn.update!(durable_id: @conversation.durable_id)
      { membershipId: member.id.to_s, submissionId: turn.id.to_s, submissionDigest: turn.payload_digest }
    end

    def with_forgery_protection
      original = ActionController::Base.allow_forgery_protection
      ActionController::Base.allow_forgery_protection = true
      yield
    ensure
      ActionController::Base.allow_forgery_protection = original
    end
end
