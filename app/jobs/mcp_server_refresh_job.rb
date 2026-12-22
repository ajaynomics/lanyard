# Lists a server's tools away from the request: the server may be slow, and the
# call must not sit inside a transaction. The settings page redraws when done.
# told: the thread of an agent whose link its owner connected this from
# (Connectors::CallbacksController), told once so it says so where the link went.
class McpServerRefreshJob < ApplicationJob
  retry_on DurableAssistants::PiDurable::Client::Error, Conversation::Submission::Refused, wait: :polynomially_longer, attempts: 10
  discard_on ActiveJob::DeserializationError # the server was removed meanwhile

  # `conversation`: the conversation whose computer runs a command connector.
  def perform(mcp_server, conversation = mcp_server.conversation, told: nil)
    mcp_server.refresh(conversation) unless executions > 1
    told&.receive(from: "the connect link you sent", via: "Approval", request_id: "connected:#{job_id}", when_busy: "steer") do
      [ "#{mcp_server.gallery&.last&.dig(:label) || mcp_server.name} is connected.",
        "It answers a connect link you sent with link_to_connect. Tell the person, where you sent the link." ]
    end
  end
end
