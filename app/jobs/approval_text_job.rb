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
    # Card texts, every kind, only to a person on Then text me (ApprovalText.offered?): a text queued before she chose otherwise stays unsent.
    return unless approval_text.user.when_missed_text? && phone&.confirmed? && approval_text.agent.texts_out? && !approval_text.agent.texts_stopped?(phone.number)
    # An ask goes by the devices she has as it's sent, not as it was queued (Delivery.sends_on?). A reply
    # answers her own text.
    return if kind == "ask" && !Delivery.sends_on?(approval_text.user, approval_text.agent)

    bodies = kind == "ask" ? approval_text.ask : [ approval_text.body(kind) ]
    # Distinct texts (ask and screen link) go PART_GAP apart (Voipms.send_text). Every kind but the ask
    # answers her text (ApprovalText::Reply).
    approval_text.agent.text(to: phone.number, body: bodies, because: (:reply unless kind == "ask"))
  rescue DurableAssistants::Carrier::Error, DurableAssistants::Carrier::Unconfirmed, Agent::TextsNotAgreed => error
    Rails.error.report(error, handled: true)
  end
end
