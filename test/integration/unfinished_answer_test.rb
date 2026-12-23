require "test_helper"
require_relative "../test_helpers/agent_test_helper"

# An answer that fails or is stopped says so plainly to everyone, whether or not they see the assistant's work
# (users.show_work), as it happens and when the page is opened again. With the work hidden, an
# answer that was only steps would otherwise leave nothing at all.
class UnfinishedAnswerTest < ActionDispatch::IntegrationTest
  include AgentTestHelper, ActiveJob::TestHelper

  STOPPED = "Stopped: this answer was cut short. Send a message to carry on.".freeze
  STALLED = "Stopped: the agent stopped making progress, so its turn was ended. Send your message again.".freeze

  setup do
    install_sidecar_settings
    sign_in_via_ajent
    claim_username
    @user = User.find_by!(oidc_sub: "42") # tenancy-ok: the test reads the person it signed in
    @conversation = create_conversation(@user.agents.sole)
    @state, @entries = { status: "running" }, []
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12(\?.*)?\z}).to_return { { body: @state.to_json } }
    stub_request(:get, %r{\A#{SIDECAR}/v1/conversations/12/entries}).to_return do
      { body: { entries: @entries, cursor: @entries.size, more: false }.to_json }
    end
    asks_and_works
  end
  teardown { remove_sidecar_settings }

  [ true, false ].each do |shown|
    test "a failed answer says so with show_work #{shown}, also when it had begun to write" do
      @user.update!(show_work: shown)
      @entries << entry(role: "assistant", content: "Your best fare is", isError: true)
      ends(failure: "request_timeout", status: "error")

      2.times do
        open_thread(shown)
        assert_said "Stopped: the model sent nothing for five minutes, so the request was given up. Send a message to try again."
        assert_select ".message__unanswered", text: "This reply failed.", count: 1
        assert_select ".work .message__unanswered", count: 0
        assert_select ".ui-bubble", text: /Your best fare is/
      end
    end

    test "a stopped answer says so with show_work #{shown}, and still does on a reload" do
      @user.update!(show_work: shown)
      ends(failure: "aborted", status: "cancelled")

      2.times do
        open_thread(shown)
        assert_said STOPPED
      end
      assert_equal "idle", @conversation.reload.shown_status, "a stop is no error in the lists"
    end

    # What it had written is kept, with no mark of a proper end (agent/runtime.mjs entryView): it is no finished answer.
    test "an answer stopped partway through its words says so with show_work #{shown}" do
      @user.update!(show_work: shown)
      @entries << entry(role: "assistant", content: "Your best fare is")
      ends(failure: "aborted", status: "cancelled")

      2.times do
        open_thread(shown)
        assert_said STOPPED
        assert_select ".ui-bubble", text: /Your best fare is/
      end
    end

    test "an answer stopped while Rails heard nothing says so with show_work #{shown}" do
      @user.update!(show_work: shown)
      @state = { status: "cancelled", failure: { reason: "aborted" } }

      open_thread(shown) # still shown working, until the page's own look at the sidecar
      open_thread(shown)
      assert_said STOPPED
      assert_equal "idle", @conversation.reload.shown_status
    end

    test "an answer ended for making no progress keeps saying why with show_work #{shown}, once its run is cancelled" do
      @user.update!(show_work: shown)
      @conversation.update!(failure: "stalled")
      @conversation.settle(execution: "error")
      @state = { status: "cancelled", failure: { reason: "aborted" } }

      2.times do
        open_thread(shown)
        assert_said STALLED
      end
      assert_equal "idle", @conversation.reload.shown_status
    end
  end

  test "words that arrive after Rails ended the answer settle the thread, and take the reason away only if they are finished" do
    { nil => true, true => false }.each do |finished, said|
      @conversation.reload.update!(failure: "stalled")
      @conversation.settle(execution: "error")
      @entries << entry(role: "assistant", content: "Your best fare is", **{ finished: }.compact)
      @conversation.sync!

      assert_equal "idle", @conversation.reload.execution_status
      get conversation_page_path(@conversation)
      said ? assert_said(STALLED) : assert_select(".chat__status-text", count: 0)
    end
  end

  test "the next answer takes the words away, and one that finishes never has them" do
    ends(failure: "aborted", status: "cancelled")
    @conversation.reload.receive_frame(seq: 5, busy: true, tail: "The mor", failure: nil)
    @entries << entry(role: "user", content: "Go on") << entry(role: "assistant", content: "The morning one.", finished: true)
    @conversation.reload.receive_frame(seq: 6, busy: false, tail: "", failure: nil)
    @state = { status: "done" }

    get conversation_page_path(@conversation)
    assert_select ".chat__status[data-status=idle] .chat__status-text", count: 0
    assert_select ".message__unanswered", count: 0
  end

  private
    # A question, then a reply of one done step and no words.
    def asks_and_works
      @entries << entry(role: "user", content: "Which fare is best?")
      @entries << entry(role: "assistant", content: "[tool: bash]", toolCalls: [ { id: "call_b", name: "bash", arguments: { command: "ls" } } ])
      @entries << entry(role: "toolResult", content: "fares.csv", toolName: "bash", toolCallId: "call_b")
      @conversation.receive_frame(seq: 1, busy: true, tail: "", failure: nil)
    end

    def entry(**attributes) = { id: (@entries.size + 1).to_s, entryId: @entries.size + 1, **attributes }

    # The run's last frame, then the sidecar as a page load finds it.
    def ends(failure:, status:)
      @state = { status:, failure: { reason: failure } }
      perform_enqueued_jobs { @conversation.reload.receive_frame(seq: 2, busy: false, tail: "", failure:) }
    end

    # The page as it is served. Once it listens it has the sidecar asked how the run stands (WorkspaceStreamsChannel),
    # which the page opened next shows.
    def open_thread(shown)
      get conversation_page_path(@conversation)
      assert_response :success
      assert_select ".chat-layout[data-show-work=#{shown}]"
      ConversationSyncJob.perform_now(@conversation.reload, refresh: true)
    end

    def assert_said(words)
      assert_select ".chat__status[data-status=error] .chat__status-text", text: words, count: 1
      assert_select ".work .chat__status", count: 0
    end
end
