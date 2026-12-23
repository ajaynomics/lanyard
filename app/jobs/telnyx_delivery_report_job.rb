# Handles Telnyx message.finalized delivery-failure webhooks (delivery_failed,
# sending_failed) by Telnyx's message UUID: marks a matching send_text Dispatch
# not_sent and notifies the assistant once via DispatchReportJob, and stamps
# code_send_failed_at on a matching pending ApprovalPhone.
class TelnyxDeliveryReportJob < ApplicationJob
  queue_as :default
  self.log_arguments = false

  def perform(message_id, status:, error_code: nil)
    return if message_id.blank? || !status.in?(%w[ delivery_failed sending_failed ])

    if (dispatch = Dispatch.find_by(provider_id: message_id.to_s, tool_name: Tool::SendText.tool_name)) # tenancy-ok: Telnyx message UUID identifies one dispatch
      dispatch.fail_delivery!(status:, error_code:)
    end

    if (phone = ApprovalPhone.find_by(code_message_id: message_id.to_s)) # tenancy-ok: Telnyx message UUID identifies one pending confirmation code
      phone.with_lock do
        phone.update!(code_send_failed_at: Time.current) unless phone.confirmed? || phone.code_send_failed_at.present?
      end
    end
  end
end
