# Her answer back by email (Conversation::AnswerBack): AgentMailer#message_from,
# queued on its own job (AnswerDeliveryJob), which never hands her words to a
# server twice. The app's own notices stay on MailDeliveryJob's retry.
class AnswerBackMailer < AgentMailer
  self.delivery_job = AnswerDeliveryJob
end
