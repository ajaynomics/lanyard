# A text an agent's number received, as voip.ms lists it, read only as the
# answer to the newest approval that agent texted the sender: the agent is
# the one whose number it went to, the person the one of its workspace's
# members whose confirmed phone (ApprovalPhone) it came from. Any other text,
# or one sent before that ask, or one already read, is not.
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

      text = person.approval_texts.where(agent: agent).order(:id).last
      text if text && @received.at.after?(text.created_at - DurableAssistants::Voipms::CLOCK_SLACK)
    end
end
