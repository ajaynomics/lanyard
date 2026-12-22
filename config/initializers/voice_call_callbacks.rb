# The voice gateway posts a call's transcript and its audio back over the private container
# network, by the web role's name, not by the public origin config.hosts names.
# Those POSTs alone skip host authorization, as the sidecar's callbacks do
# (pi_durable_callbacks.rb): it is never served to a browser, carries no
# cookie, and refuses anything without the call trigger's token or sent from
# outside the host (VoiceGateway). Every other path keeps
# production's DNS-rebinding protection unchanged.
from_gateway = %r{\A/voice/calls/[^/]+/(?:transcript|recording)\z}
previous = Rails.application.config.host_authorization[:exclude]
Rails.application.config.host_authorization = Rails.application.config.host_authorization.merge(
  exclude: ->(request) { previous&.call(request) || (request.post? && from_gateway.match?(request.path)) }
)
