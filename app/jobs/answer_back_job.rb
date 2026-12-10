# Texts her final answer back (Conversation::AnswerBack#text_answer), off the
# request that settled her run. Built here, so the queue holds neither the
# number nor the words. Never retried: a text that may have gone must not go
# twice. A part voip.ms refused is sent again inside (Conversation::AnswerBack#text).
class AnswerBackJob < ApplicationJob
  queue_as :default
  # Her answer's parts go back to back from here (Voipms.send_text); an approval's ask to her people waits for it.
  limits_concurrency key: ->(submission, _) { submission.conversation.agent }, group: "agent_texts", duration: 10.minutes

  def perform(submission, reply)
    Conversation::AnswerBack.new(submission).text_answer(reply.content)
  end
end
