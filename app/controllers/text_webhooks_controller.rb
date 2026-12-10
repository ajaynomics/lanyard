# voip.ms asks this address for each text to an agent's number: its SMS URL
# callback, set on the number as https://APP/sms/TOKEN?id={ID}&from={FROM}&to={TO}&message={MESSAGE}
# (PhoneNumberOrder.sms_callback). The install's own token in the path admits
# it (VOIPMS__SMS_TOKEN), compared in constant time; with none set, or any
# other, 404. Admitted, the text is read back from voip.ms by its id
# (ApprovalTextReplyJob): only that answers an approval text
# (ApprovalText::Reply), as a leaked token could write the callback's words.
# Any other text goes to the agent's thread, from anyone, by the callback's
# words where it gives them (TextReceiveJob). voip.ms wants "ok" back, or it
# asks again.
class TextWebhooksController < ActionController::API
  wrap_parameters false
  rate_limit to: 600, within: 1.minute, name: "address"

  def create
    token = DurableAssistants::Voipms.setting(:sms_token).to_s
    return head :not_found unless token.length >= 32 && ActiveSupport::SecurityUtils.secure_compare(token, params[:token].to_s)

    id = params[:id].to_s
    ApprovalTextReplyJob.perform_later(id, **sent) if id.match?(/\A[1-9]\d{0,17}\z/)
    render plain: "ok"
  end

  private
    # Its sender and number, where both are numbers, and its words with them where it has any.
    def sent
      from, to, body = params.values_at(:from, :to, :message).map(&:to_s)
      return {} unless [ from, to ].all? { it.match?(/\A\d{1,15}\z/) }
      body.present? ? { from:, to:, body:, at: Time.current } : { from:, to: }
    end
end
