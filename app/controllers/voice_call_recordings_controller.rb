# The call bridge posts a call's WAV here, as it posts the transcript (VoiceGateway). Only a call made since
# OutboundCall::AUDIO_SINCE takes one, once. The body is copied out first (OutboundCall.copy_upload), which keeps the cap.
class VoiceCallRecordingsController < ActionController::API
  rate_limit to: 60, within: 1.minute
  include VoiceGateway

  TYPES = %w[ audio/wav audio/x-wav audio/wave ].freeze

  def create
    # Rails' content_length is 0 with no header; the header itself says whether one was sent.
    return head :length_required if request.get_header("CONTENT_LENGTH").blank?
    return head :content_too_large if request.content_length > OutboundCall::AUDIO_BYTES
    # A deleted agent's call is kept as it was when the agent went (OutboundCall.keep_after): nothing more comes in.
    call = OutboundCall.with_agent.find_by(key: params[:key].to_s) # tenancy-ok: the install's trigger bearer admits it; the key names one call
    return head :not_found unless call
    return head :forbidden unless call.takes_audio?
    return head :unsupported_media_type unless request.media_type.in?(TYPES)
    return head :content_too_large unless (file = OutboundCall.copy_upload(request.body))
    return head :unprocessable_content unless OutboundCall.wav?(file)
    call.keep_audio(file)
    head :no_content
  ensure
    file&.close!
  end
end
