require "test_helper"
require_relative "../../test_helpers/agent_test_helper"

# A run its computer couldn't start (computer_unavailable) is not left idle:
# the thread keeps working, and a little later the sidecar runs it again on
# the thread as it stands, which answers the person's message once
# (Conversation::ComputerRetry). Only after the last try is the stop said.
class Conversation::ComputerRetryTest < ActiveSupport::TestCase
  include AgentTestHelper
  include ActiveJob::TestHelper

  setup do
    install_sidecar_settings
    @agent = create_user.agents.sole
    @conversation = create_conversation(@agent)
    @scope = { actorId: @agent.user_id.to_s, workspaceId: @agent.id.to_s }
    stub_request(:get, %r{#{SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [], cursor: nil, more: false }.to_json)
    @continued = stub_request(:post, "#{SIDECAR}/v1/conversations/12/continuations").to_return(body: { continued: true }.to_json)
    snapshot "running"
  end
  teardown { remove_sidecar_settings }

  test "an accepted message whose run its computer stopped is run again, and answered" do
    frame busy: true
    assert_enqueued_with(job: ConversationComputerRetryJob, args: [ @conversation ]) { frame busy: false, failure: "computer_unavailable" }
    assert_equal "running", @conversation.reload.execution_status, "still working, not stopped"
    assert_nil @conversation.failure
    assert_nil @conversation.error_told_at, "nobody is told it stopped"

    perform_enqueued_jobs(only: ConversationComputerRetryJob)
    assert_requested @continued, times: 1
    assert_requested :post, "#{SIDECAR}/v1/conversations/12/continuations", body: hash_including(@scope.stringify_keys)

    frame busy: true
    frame busy: false
    assert_equal "idle", @conversation.reload.execution_status
    assert_nil @conversation.failure
    assert_equal 0, @conversation.computer_retries, "a later stop gets its tries again"
  end

  test "after the last try the stop is said, as today" do
    Conversation::ComputerRetry::WAITS.size.times do
      frame busy: false, failure: "computer_unavailable"
      assert_equal "running", @conversation.reload.execution_status
      perform_enqueued_jobs(only: ConversationComputerRetryJob)
    end
    assert_requested @continued, times: Conversation::ComputerRetry::WAITS.size

    assert_no_enqueued_jobs(only: ConversationComputerRetryJob) { frame busy: false, failure: "computer_unavailable" }
    assert_equal [ "error", "computer_unavailable" ], @conversation.reload.values_at(:execution_status, :failure)
  end

  test "a page load or the minute's sweep that finds the run stopped by its computer tries again too, once" do
    snapshot "error", failure: "computer_unavailable"
    assert_enqueued_jobs(1, only: ConversationComputerRetryJob) do
      @conversation.reload.refresh_status!
      @conversation.reload.refresh_status!
    end
    assert_equal [ "running", nil ], @conversation.reload.values_at(:execution_status, :failure)
    assert_equal 1, @conversation.computer_retries
  end

  test "a thread already stopped by its computer before this is picked up by the sweep" do
    @conversation.update!(execution_status: "error", status: "error", failure: "computer_unavailable")
    snapshot "error", failure: "computer_unavailable"

    assert_enqueued_with(job: ConversationComputerRetryJob) { ConversationRecoveryJob.perform_now }
    assert_equal [ "running", nil ], @conversation.reload.values_at(:execution_status, :failure)
  end

  test "other stops are not tried again" do
    assert_no_enqueued_jobs(only: ConversationComputerRetryJob) { frame busy: false, failure: "computers_busy" }
    assert_equal [ "error", "computers_busy" ], @conversation.reload.values_at(:execution_status, :failure)
  end

  private
    def frame(busy:, failure: nil)
      @conversation.reload.receive_frame(seq: (@seq = @seq.to_i + 1), busy: busy, tail: "", failure: failure)
    end

    def snapshot(status, failure: nil)
      stub_request(:get, "#{SIDECAR}/v1/conversations/12").with(query: @scope)
        .to_return(body: { status: status, failure: (failure && { reason: failure }) }.compact.to_json)
    end
end
