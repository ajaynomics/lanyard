# Tells the agent her answer back by text didn't go, or may not have (Conversation::AnswerBack#text), as a
# send_text refused tells her: she can send it another way, or say so. It keeps its request id, so a retry is the
# same message, sent once.
class AnswerBackReportJob < ApplicationJob
  retry_on DurableAssistants::PiDurable::Client::Error, Conversation::Submission::Refused, wait: :polynomially_longer, attempts: 10
  discard_on ActiveJob::DeserializationError

  def perform(submission, text)
    submission.conversation.receive(from: "your answer texted back", via: "Approval",
      request_id: "answer_back:#{submission.id}", when_busy: "steer") do
      [ text, "It answers your last reply, which was to go back by text. Tell the person what matters another way." ]
    end
  end
end
