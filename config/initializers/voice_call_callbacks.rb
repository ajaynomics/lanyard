# The voice gateway posts a call's transcript back over the private container
# network, by the web role's name, not by the public origin config.hosts names.
# That POST alone skips host authorization, as the sidecar's callbacks do
# (pi_durable_callbacks.rb): it is never served to a browser, carries no
# cookie, and refuses anything without the call trigger's token or sent from
# outside the host (VoiceCallTranscriptsController). Every other path keeps
# production's DNS-rebinding protection unchanged.
transcript = %r{\A/voice/calls/[^/]+/transcript\z}
previous = Rails.application.config.host_authorization[:exclude]
Rails.application.config.host_authorization = Rails.application.config.host_authorization.merge(
  exclude: ->(request) { previous&.call(request) || (request.post? && transcript.match?(request.path)) }
)
