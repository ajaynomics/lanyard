# A text an agent's number received, as voip.ms lists it or as Telnyx signed
# it (TelnyxTextsController), matched to the open
# ask that agent texted the sender: YES with a code matches its approval by
# code (so an older open ask is never stranded behind a newer one), WENT the
# newest dispatch, and NO or other replies prefer the newest live ask. Any
# other text, or one sent before that ask, or one already read, is not.
class ApprovalText::Reply
  def initialize(id:, received:)
    @id, @received = id, received
  end

  # The kind of text it was answered with, :read for one answered before,
  # or nil for a text that answers nothing (ApprovalTextReplyJob then takes
  # it to the agent's thread).
  def answer!
    text = asked or return
    kind = text.answer(@received.body, id: @id) or return
    ApprovalTextJob.perform_later(text, kind) unless kind == :read
    kind
  end

  private
    def asked
      agent = Agent.find_by(phone_number: @received.to) or return # tenancy-ok: a number belongs to one agent install-wide
      person = ApprovalPhone.person_in(agent.workspace, @received.from) or return

      # A YES with a code matches its approval by code, WENT the newest dispatch, never a question texted since.
      # Approval answers by text only from a person on Then text me (users.when_missed).
      texts = person.approval_texts.where(agent: agent).includes(invocation: :dispatch).order(id: :desc).to_a
      texts = texts.reject { it.kind == :approval } unless person.when_missed_text?
      if (replayed = texts.find { it.replied?(@id) })
        return replayed
      end

      body = @received.body.to_s
      text = case ApprovalText.answered_by(body)
      when :approval
        approvals = texts.select { it.kind == :approval }
        code = ApprovalText::YES.match(body)[1]
        approvals.find { it.matches_code?(code) } || approvals.find(&:live?) || approvals.first
      when :dispatch
        texts.find { it.kind == :dispatch }
      else
        texts.find(&:live?) || texts.first
      end
      text if text && @received.at.after?(text.created_at - DurableAssistants::Voipms::CLOCK_SLACK)
    end
end
