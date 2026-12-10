# One text about an approval (ApprovalText#body), from its agent's own number
# to the person's confirmed phone. Built here, so the queue holds neither the
# number, the code nor an ask's screen link. Never retried: a send that may have gone must not go
# twice (Voipms::Unconfirmed); the card on the web is always there.
class ApprovalTextJob < ApplicationJob
  queue_as :default
  # Never among the parts of her answer going back (AnswerBackJob): it waits for them, as they for it.
  limits_concurrency key: ->(approval_text, _) { approval_text.agent }, group: "agent_texts", duration: 10.minutes

  def perform(approval_text, kind)
    phone = approval_text.user.approval_phone
    return unless phone&.confirmed? && approval_text.agent.texts? && !approval_text.agent.texts_stopped?(phone.number)

    bodies = kind == "ask" ? approval_text.ask : [ approval_text.body(kind) ]
    # One run of parts, each SMS five seconds after the one before (Voipms.send_text).
    approval_text.agent.text(to: phone.number, body: bodies)
  rescue DurableAssistants::Voipms::Error, DurableAssistants::Voipms::Unconfirmed => error
    Rails.error.report(error, handled: true)
  end
end
