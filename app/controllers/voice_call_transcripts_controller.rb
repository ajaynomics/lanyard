# The voice gateway posts a placed call's transcript here when the call ends
# (Tool::PlaceCall, OutboundCall#record), with the call trigger's own bearer.
# Like the sidecar's routes (Sidecar::PrivateController), it answers only
# inside the host: anything through the proxy or Cloudflare finds nothing.
class VoiceCallTranscriptsController < ActionController::API
  wrap_parameters false
  rate_limit to: 60, within: 1.minute
  before_action :refuse_from_outside, :authenticate

  BYTES = 512.kilobytes

  def create
    return head :content_too_large if request.content_length.to_i > BYTES
    call = OutboundCall.find_by(key: params[:key].to_s) # tenancy-ok: the install's trigger bearer admits it; the key names one call
    return head :not_found unless call

    lines, recording = request.request_parameters.values_at("lines", "recording")
    return head :unprocessable_content unless OutboundCall.lines?(lines) && (recording.nil? || OutboundCall::RECORDING.match?(recording.to_s))
    call.record(lines, recording:) ? head(:no_content) : head(:conflict)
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
