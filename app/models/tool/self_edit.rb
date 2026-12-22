# A change an agent makes to itself: its instructions (Tool::ChangeYourself),
# or its skills, which become part of its instructions once read
# (Tool::SaveSkill, Tool::ArchiveSkill; agent/extensions.mjs). Asked first
# wherever its own-instruction setting says (Agent#asks_own_instruction_change?),
# never "Always", and run only once allowed or where nothing asks.
module Tool::SelfEdit
  extend ActiveSupport::Concern

  included do
    # "Always" would let mail or a page the agent read rewrite it unseen.
    asks :approval, always: false
    changes_itself
  end

  def asks = (super if every_time? || invocation.awaiting_person?)

  def every_time? = agent.asks_own_instruction_change?
  def even_approving_everything? = every_time?

  private
    # An unanswered card or an old claim must not run as an unasked change.
    def allowed!(stale)
      approval = invocation.approval
      approved = invocation.approved? && approval&.decision == "approve"
      unasked = invocation.pending? && approval.nil? && !every_time?
      raise Tool::Refusal, stale unless approved || unasked
      approval
    end
end
