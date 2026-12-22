require "test_helper"
require_relative "../../../test_helpers/agent_test_helper"

class Agent::VoiceCall::ReportTest < ActiveSupport::TestCase
  include AgentTestHelper

  setup do
    install_sidecar_settings
    @agent = create_user(email: "operator@example.com").agents.sole
    @member = @agent.workspace.owner_membership
    @member.update!(phone_number: "4165550100")
    @call = @agent.voice_calls.create!(outcome: "accepted", delivery_id: "fixture", body_digest: "fixture",
      caller_assertion_digest: "fixture", matched_workspace_id: @agent.workspace_id, matched_membership_id: @member.id)
    @report = @call.create_post_call_report!(workspace_id: @agent.workspace_id, actor_id: @agent.user_id, matched_at_answer: true)
    @report.capture("Caller: private fixture words", incomplete: false)
    create_conversation(@agent)
    @url = "#{SIDECAR}/v1/conversations/12"
    @summarize = stub_request(:post, "#{@url}/phone-summaries").to_return(body: {}.to_json)
    @post = stub_request(:post, "#{@url}/phone-reports").to_return(body: { id: 7 }.to_json)
    stub_request(:get, %r{\A#{@url}/entries}).to_return(body: { entries: [], cursor: nil }.to_json)
  end

  teardown { remove_sidecar_settings }

  test "refused summaries publish a fixed notice once and never resend the transcript" do
    @summarize.to_return(body: {}.to_json)
    @post.with { |request| JSON.parse(request.body).fetch("content").end_with?("Call summary unavailable.") }

    2.times { @report.reload.publish }

    assert_requested @summarize, times: 1
    assert_requested @post, times: 1
    assert_nil @report.reload.summary
    assert @report.posted_at
  end

  test "a sidecar error during summarize reaches VoiceCallReportJob retry_on and retries instead of settling nil" do
    summarize = stub_request(:post, "#{@url}/phone-summaries")
      .to_return(status: 503, body: { error: "unavailable" }.to_json).then
      .to_return(body: { summary: "Recovered summary." }.to_json)

    assert_raises(DurableAssistants::PiDurable::Client::Error) { @report.publish }
    assert_nil @report.reload.settled_at
    assert_nil @report.claimed_at

    @report.reload.publish
    assert_equal "Recovered summary.", @report.reload.summary
    assert @report.posted_at
    assert_requested summarize, times: 2
  end

  test "a decryption error during summarize reports to Rails.error and settles unavailable" do
    @report.define_singleton_method(:transcript) { raise ActiveRecord::Encryption::Errors::Decryption }

    assert_error_reported(ActiveRecord::Encryption::Errors::Decryption) { @report.publish }
    assert @report.reload.settled_at
    assert_nil @report.summary
    assert @report.posted_at
  end

  test "diagnostics stay off both the summary request and the conversation notice" do
    attempt = "00000000-0000-4000-8000-000000000001"
    data = { "submissionId" => "7", "generations" => { "41" => { attempt => [ "present", 2 ] } } }
    @report.record_diagnostics({ [ :fixture, "12", data ] => nil }) { { fixture: [ "7", "12" ] } }
    assert @report.reload.diagnostics.present?

    observed = []
    summarize = stub_request(:post, "#{@url}/phone-summaries").to_return do |request|
      observed << JSON.parse(request.body)
      { body: { summary: "Fictional summary" }.to_json }
    end
    post = stub_request(:post, "#{@url}/phone-reports").to_return do |request|
      observed << JSON.parse(request.body)
      { body: { id: 7 }.to_json }
    end
    @report.publish

    assert_requested summarize, times: 1
    assert_requested post, times: 1
    assert_equal 2, observed.size
    assert_includes observed.last.fetch("content"), "Fictional summary"
    observed.each do |body|
      assert_not_includes body.to_json, attempt
      assert_not_includes body.to_json, "diagnostics"
    end
  end

  test "a password said on the call reaches what the model summarizes and the notice whole" do
    secret = "Hunter2!x9" # made up, gitleaks:allow
    @report.update!(transcript: "Caller: my bank password is #{secret}")
    observed = []
    stub_request(:post, "#{@url}/phone-summaries").to_return do |request|
      observed << JSON.parse(request.body)
      { body: { summary: "She said her bank password is #{secret}." }.to_json }
    end
    stub_request(:post, "#{@url}/phone-reports").to_return do |request|
      observed << JSON.parse(request.body)
      { body: { id: 7 }.to_json }
    end

    @report.publish

    assert_equal 2, observed.size
    observed.each { assert_includes it.to_json, secret }
    assert_not_includes observed.to_json, "[masked]"
  end

  test "cumulative diagnostics stay bounded without changing the report timestamp" do
    timestamps = @report.attributes.slice("created_at", "updated_at")
    attempts = (1..320).to_h { |i| [ format("00000000-0000-4000-8000-%012x", i), [ "absent", 1 ] ] }
    polls = attempts.each_slice(64).to_h do |part|
      [ [ :fixture, "12", { "submissionId" => "7", "generations" => { "41" => part.to_h } } ], nil ]
    end
    @report.record_diagnostics(polls) { { fixture: [ "7", "12" ] } }

    assert_equal attempts.first(300).to_h, @report.reload.diagnostics.dig("generations", "41", "dispatch")
    assert_equal timestamps, @report.attributes.slice("created_at", "updated_at")
  end

  test "recovery after a lost worker never spends the claimed attempt" do
    @report.update!(claimed_at: 31.seconds.ago)
    @report.reload.publish(recover: true)
    @report.reload.publish

    assert_not_requested @summarize
    assert_requested @post, times: 1
    assert_nil @report.summary
    assert @report.posted_at
  end

  test "an in-flight claim is not replaced by the fixed failure before its deadline" do
    @report.update!(claimed_at: Time.current)
    @report.reload.publish(recover: true)

    assert_not_requested @summarize
    assert_not_requested @post
    assert_nil @report.reload.settled_at
  end

  test "revoked callers and moved workspaces cannot submit transcript words" do
    @member.update!(phone_number: "4165550101", updated_at: 1.second.from_now)
    @report.publish
    assert_not_requested @summarize
    assert_requested @post, times: 1

    other = create_user(name: "Bob").personal_workspace
    call = @agent.voice_calls.create!(outcome: "accepted", delivery_id: "other", body_digest: "fixture")
    report = call.create_post_call_report!(workspace_id: @agent.workspace_id, actor_id: @agent.user_id, matched_at_answer: true)
    report.capture("Caller: private fixture", incomplete: false)
    @agent.update_column(:workspace_id, other.id)
    report.publish
    assert_not_requested @summarize
    assert_requested @post, times: 1
    assert_nil report.reload.posted_at
  end
end
