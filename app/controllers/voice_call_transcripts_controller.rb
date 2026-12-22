# The voice gateway posts a placed call's transcript here when the call ends
# (Tool::PlaceCall, OutboundCall#record), with the call trigger's own bearer,
# from inside the host alone (VoiceGateway).
class VoiceCallTranscriptsController < ActionController::API
  wrap_parameters false
  rate_limit to: 60, within: 1.minute
  include VoiceGateway

  BYTES = 512.kilobytes

  def create
    return head :content_too_large if request.content_length.to_i > BYTES
    # A deleted agent's call is kept as it was when the agent went (OutboundCall.keep_after): nothing more comes in.
    call = OutboundCall.with_agent.find_by(key: params[:key].to_s) # tenancy-ok: the install's trigger bearer admits it; the key names one call
    return head :not_found unless call

    lines, recording, transcription_failed, voicemail_left =
      request.request_parameters.values_at("lines", "recording", "transcription_failed", "voicemail_left")
    return head :unprocessable_content unless OutboundCall.lines?(lines) &&
      (recording.nil? || OutboundCall::RECORDING.match?(recording.to_s)) && flag?(transcription_failed) && flag?(voicemail_left)
    call.record(lines, recording:, transcription_failed: transcription_failed == true, voicemail_left: voicemail_left == true) ?
      head(:no_content) : head(:conflict)
  end

  private
    # A JSON true or false, or absent: never "false" or 1, read as true.
    def flag?(value) = value.nil? || value.in?([ true, false ])
end
