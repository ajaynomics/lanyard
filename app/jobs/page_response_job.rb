# Hands a page's response to its agent the way mail arrives
# (Conversation#receive): untrusted, waiting in its inbox unless urgent. The
# request id makes a retry the same message, sent once.
class PageResponseJob < ApplicationJob
  retry_on DurableAssistants::PiDurable::Client::Error, Conversation::Submission::Refused, wait: :polynomially_longer, attempts: 10
  discard_on ActiveJob::DeserializationError

  def perform(response)
    page = response.page
    page.agent.conversation.receive(response.text, from: "a visitor to your page \"#{page.title}\"", via: "Page",
      request_id: "page_response:#{response.id}")
  end
end
