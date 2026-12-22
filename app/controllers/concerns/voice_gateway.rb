# What the voice gateway posts back when a call ends (VoiceCallTranscriptsController, VoiceCallRecordingsController),
# with the call trigger's own bearer. Like the sidecar's routes (Sidecar::PrivateController), it answers only
# inside the host: anything through the proxy or Cloudflare finds nothing.
module VoiceGateway
  extend ActiveSupport::Concern

  included do
    before_action :refuse_from_outside, :authenticate
  end

  private
    def refuse_from_outside
      head :not_found if Sidecar::PrivateController::FROM_OUTSIDE.any? { request.headers[it].present? } ||
        DurableAssistants.public_hosts.include?(request.host)
    end

    def authenticate
      token = DurableAssistants::CallTrigger.token
      head :unauthorized unless token && ActiveSupport::SecurityUtils.secure_compare("Bearer #{token}", request.authorization.to_s)
    end
end
