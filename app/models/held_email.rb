# Mail or a text held for sending hours before they went ("No quiet
# hours"). Nothing is held any more; what was held at the deploy goes on the
# next sweep (HeldEmailSweepJob), whatever time it was held for, through the
# same mailer, so the owner's forced Bcc goes too, and the agent is told once.
# Removed, with its table, in the deploy after 0 held or sending.
class HeldEmail < ApplicationRecord
  encrypts_content :error

  STATES = %w[ held sending sent cancelled failed ].freeze
  # Sending, with no word back after this: whether it went is unknown, so it
  # is never sent again (as Invocation::RUN_LIMIT).
  SEND_LIMIT = 5.minutes

  belongs_to :conversation
  belongs_to :invocation
  belongs_to :cancelled_by, class_name: "User", optional: true

  enum :state, STATES.index_by(&:itself), default: :held
  delegate :agent, to: :conversation

  after_commit -> { invocation.show }, on: :update, if: :saved_change_to_state?

  def self.sweep
    held.find_each(&:send_now) # tenancy-ok: the sweep sends every owner's held mail
    sending.where(updated_at: ...SEND_LIMIT.ago).find_each(&:lost) # tenancy-ok: and settles every owner's lost sends
  end

  def to = Array(invocation.arguments["to"])
  def subject = invocation.arguments["subject"]
  def text? = invocation.tool_name == Tool::SendText.tool_name
  def noun = text? ? "text" : "email"

  # Still held: it goes, once.
  def send_now
    return unless with_lock { held? && update!(state: :sending) }
    result = (text? ? Tool::SendText : Tool::SendEmail).new(invocation).send_held
    update!(state: :sent, sent_at: Time.current)
    if result.try(:key?, :unknown)
      tell "The #{described}, may or may not have gone: #{result[:note]}"
    else
      tell "The #{described}, was sent #{Conversation.stamp(sent_at, agent.time_zone)}."
    end
  rescue Tool::Refusal => refusal
    update!(state: :failed, error: refusal.message.truncate(1_000))
    tell "The #{described}, was not sent: #{error}"
  end

  def lost
    settled = with_lock { update!(state: :failed, error: Invocation::LOST) if sending? }
    tell "The #{described}, may or may not have gone: #{error}" if settled
  end

  private
    def described = "#{noun} to #{to.to_sentence}, #{(subject || invocation.arguments["body"].to_s.truncate(60)).to_json}, held for your sending hours"

    # Once, by its request id: a retry is the same message.
    def tell(text) = HeldEmailReportJob.perform_later(self, text)
end
