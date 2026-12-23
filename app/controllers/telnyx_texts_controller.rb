# Telnyx posts each text to an agent's number here (docs/phone.md), signed with
# its ed25519 key over "<timestamp>|<body>". Only an event that key signed
# within five minutes is read (DurableAssistants::Telnyx.verified_event):
# anything else gets 401 and nothing is saved. A received text to an agent's
# number goes the way a voip.ms text read back from voip.ms does
# (ApprovalTextReplyJob, then TextReceiveJob and Agent::IncomingText), by
# Telnyx's id, so a retried event is one message: its checked signature stands
# for voip.ms's listing, so it may answer an approval text or confirm a phone
# by its code. Any other event, or a text
# to a number no agent has, from outside +1 or with no id, is answered 200 and
# dropped, logged by its kind only.
class TelnyxTextsController < ActionController::API
  wrap_parameters false
  rate_limit to: 600, within: 1.minute, name: "address"

  def create
    event = DurableAssistants::Telnyx.verified_event(request.raw_post, signature: request.headers["Telnyx-Signature-Ed25519"],
      timestamp: request.headers["Telnyx-Timestamp"])
    return head :unauthorized unless event

    receive(event) if event.type == "message.received"
    finalize(event) if event.type == "message.finalized"
    head :ok
  end

  private
    def finalize(event)
      return if event.id.blank? || !event.status.in?(%w[ delivery_failed sending_failed ])

      TelnyxDeliveryReportJob.perform_later(event.id, status: event.status, error_code: event.error_code)
    end
    def receive(event)
      unless event.to && Agent.exists?(phone_number: event.to) # tenancy-ok: a number belongs to one agent install-wide
        return Rails.logger.info("Telnyx text dropped: no agent has its number")
      end
      return Rails.logger.info("Telnyx text dropped: not from a +1 number") unless event.from
      return Rails.logger.info("Telnyx text dropped: it has no id") if event.id.blank?
      ApprovalTextReplyJob.perform_later("telnyx:#{event.id}", signed: true, from: event.from, to: event.to, body: event.text.to_s, at: Time.current,
        **{ answered: event.answered }.compact)
    end

    def process_action(...)
      # A text's words and numbers are read only once its signature is checked, and never logged.
      request.request_parameters = {}
      super
    end
end
