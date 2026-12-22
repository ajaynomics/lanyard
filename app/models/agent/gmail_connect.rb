# Her Google service, connected from a link sent to her owner, with no sign-in to the app (ConnectGoogleLinksController):
# her welcome email's Gmail link (WelcomeMailer), which lasts three days since a welcome email may wait to be read, or
# the link she sends for Gmail, Calendar or Drive (Tool::LinkToConnect), which lasts as its links do. It is a signed
# message carrying her id, its lapse time and the service (her own, a short SignedToken per service), which live?
# checks, so a lapsed or used link is still known to be hers and can say whom to text for a new one. One signed before
# it named a service is for Gmail.
#
# Its button's POST issues a fresh one-use start at the existing Google start (GoogleAccountStart) for her owner's own
# address alone, on a connector on her thread made off for it, at the gallery's scope: the connector an in-app Connect
# makes, turned on once signed in (GoogleAccountStart#save_grant), for her thread alone. Once connected, the link is spent.
class Agent::GmailConnect
  LASTS = 3.days
  PURPOSE = :connect_google
  NAME = "gmail".freeze
  SERVICES = %w[ gmail calendar drive ].freeze

  attr_reader :agent, :service

  def self.token_for(agent, service = NAME, lasts: LASTS) = verifier.generate([ agent.id, lasts.from_now.to_i, service ], purpose: PURPOSE)

  # Her link, as her welcome email and the page after her code give it: self-serve, on the app's own origin, the only
  # one the Google start answers on (GoogleAccountStart.canonical_origin). Nil where there is none to give.
  def self.link(agent)
    return unless agent.workspace.self_serve? && agent.conversation && GoogleAccountStart.canonical_origin

    url(token_for(agent))
  end

  # The link she sends for `service` (Tool::LinkToConnect), or nil where it can't be one of these: short enough to text
  # whole (SignedToken).
  def self.link_for(agent, service, lasts:)
    return unless service.in?(SERVICES) && agent.conversation && GoogleAccountStart.canonical_origin

    url(SignedToken.generate(purpose(service), agent.id, expires_in: lasts))
  end

  def self.purpose(service) = "connect_google_#{service}"

  def self.url(token) = URI.join(GoogleAccountStart.canonical_origin, Rails.application.routes.url_helpers.connect_google_link_path(token)).to_s

  # Whatever a token signed here names, lapsed or not; nil for any other.
  def self.from_token(token)
    SERVICES.each do |service|
      id, lapses_at = SignedToken.read(token, purpose(service))
      return new(Agent.find_by(id: id), lapses_at.to_i, service) if id && Agent.exists?(id: id) # tenancy-ok: as below
    end
    id, lapses_at, service = verifier.verified(token.to_s, purpose: PURPOSE)
    service ||= NAME
    agent = Agent.find_by(id: id) if id && service.in?(SERVICES) # tenancy-ok: the signed token names her, and only her name is shown before its checks
    new(agent, lapses_at, service) if agent
  end

  def self.verifier = Rails.application.message_verifier("agent/gmail_connect")

  def initialize(agent, lapses_at = nil, service = NAME)
    @agent, @lapses_at, @service = agent, lapses_at, service
  end

  def live? = @lapses_at.to_i > Time.current.to_i && !used?

  def used? = connector&.oauth_tokens.present? && !connector.resignable_google_link?

  def gmail? = service == NAME

  def entry = DurableAssistants.config(:connectors, :gallery, service.to_sym)

  # A fresh one-use token for the existing Google start, or nil where the link is spent or Google's start won't
  # take one (GoogleAccountStart.issue!).
  def start_token
    return unless live?

    owner = agent.user
    target = connector || make_connector
    GoogleAccountStart.issue!(target, by: owner, issued_email: owner.email, expected_email: owner.email,
      resign: target.resignable_google_link?)
  rescue ActiveRecord::RecordNotFound, ActiveRecord::RecordInvalid, GoogleAccountStart::InvalidAddress => error
    Rails.error.report(RuntimeError.new("Gmail connect start token failed (#{error.class.name})"), handled: true, context: { agent_id: agent.id })
    nil
  end

  def connector = agent.conversation&.mcp_servers&.find_by(name: service)

  private
    def make_connector
      agent.conversation.mcp_servers.create!(**McpServer.gallery_attributes(service.to_sym), user: agent.user, name: service, enabled: false)
    end
end
