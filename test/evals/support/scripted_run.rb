# Her model, scripted for an eval scenario: the calls the sidecar would make
# (Invocation.receive) and the end of her run on the last message
# (Conversation#answer_back). Expects @conversation, with the sidecar stubbed at
# SIDECAR/v1/conversations/12 as the eval files do.
module EvalScriptedRun
  # Her call of `tool` with `arguments`, as the sidecar makes it; the invocation it makes or finds.
  def calls(call_id, tool, arguments)
    payload = invocation_payload(@conversation, tool: tool, arguments: arguments, call_id: call_id)
    Invocation.receive(@conversation, task_id: payload[:taskId], call_id: call_id, tool: tool, arguments: arguments, digest: payload[:digest])
    @conversation.invocations.find_by!(call_id: call_id)
  end

  # Her run on the last message ends in `reply`; `tool_call` names a call she made in it.
  def run_ends(reply, tool_call: nil)
    request_id = @conversation.submissions.order(:id).last&.request_id
    @entry = @entry.to_i + 2
    assistant = { id: "a-#{@entry}", entryId: @entry, role: "assistant", content: reply }
    assistant[:toolCalls] = [ { id: tool_call, name: @conversation.invocations.find_by(call_id: tool_call)&.tool_name } ] if tool_call
    stub_request(:get, %r{\A#{AgentTestHelper::SIDECAR}/v1/conversations/12/entries}).to_return(body: { entries: [
      { id: "u-#{@entry}", entryId: @entry - 1, role: "user", content: "[Message]", requestId: request_id }, assistant ],
      cursor: nil, more: false }.to_json)
    conversation = @conversation.reload
    conversation.receive_frame(seq: 1, busy: true, tail: reply, failure: nil)
    perform_enqueued_jobs { conversation.receive_frame(seq: 2, busy: false, tail: "", failure: nil) }
    conversation.receive_frame(seq: 3, busy: false, tail: "", failure: nil)
  end
end
