# Tells the agent her answer didn't go to someone outside (Conversation::AnswerBack#held_back), without its words: they
# may be about someone else. Its request id is the message's, so a retry or a replay is the same report, sent once.
class AnswerHeldBackJob < ApplicationJob
  retry_on DurableAssistants::PiDurable::Client::Error, Conversation::Submission::Refused, wait: :polynomially_longer, attempts: 10
  discard_on ActiveJob::DeserializationError

  def perform(submission, tool, to)
    submission.conversation.receive(from: "your answer held back", via: "Approval",
      request_id: "answer_held_back:#{submission.id}", when_busy: "steer") do
      [ "Your last answer was not sent to #{Workspace::Contact.label(to)}. Something from another person was still open when you wrote it, " \
        "so parts of it may not be meant for them. They have had no reply to their last message.",
        "Don't send them that answer. If they need a reply, write a new one with only what is meant for them, and send it with #{tool} to #{to}." ]
    end
  end
end
