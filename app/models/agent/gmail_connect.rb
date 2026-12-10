# Her Gmail, connected from her welcome email's link with no sign-in to the app (ConnectGoogleLinksController,
# WelcomeMailer). The link is signed for her and for Google, and lasts as a connect link does
# (Tool::LinkToConnect::LASTS). It is a signed message carrying her id and its lapse time, which live? checks, so a
# lapsed or used link is still known to be hers and can say whom to text for a new one.
#
# Its button's POST issues a fresh one-use start at the existing Google start (GoogleAccountStart), which binds to her the
# Gmail of her owner's own address alone, at the gallery's scope, on a connector on her thread made off for it.
# Once that Gmail is connected, the link is spent.
class Agent::GmailConnect
  LASTS = Tool::LinkToConnect::LASTS
  PURPOSE = :connect_google
  NAME = "gmail".freeze

  attr_reader :agent

  def self.token_for(agent) = verifier.generate([ agent.id, LASTS.from_now.to_i ], purpose: PURPOSE)

  # Her link, as her welcome email and the page after her code give it: self-serve, on the app's own origin, the only
  # one the Google start answers on (GoogleAccountStart.canonical_origin). Nil where there is none to give.
  def self.link(agent)
    origin = GoogleAccountStart.canonical_origin
    return unless agent.workspace.self_serve? && agent.conversation && origin

    URI.join(origin, Rails.application.routes.url_helpers.connect_google_link_path(token_for(agent))).to_s
  end

  # Whatever a token signed here names, lapsed or not; nil for any other.
  def self.from_token(token)
    id, lapses_at = verifier.verified(token.to_s, purpose: PURPOSE)
    agent = Agent.find_by(id: id) if id # tenancy-ok: the signed token names her, and only her name is shown before its checks
    new(agent, lapses_at) if agent
  end

  def self.verifier = Rails.application.message_verifier("agent/gmail_connect")

  def initialize(agent, lapses_at = nil)
    @agent, @lapses_at = agent, lapses_at
  end

  def live? = @lapses_at.to_i > Time.current.to_i && !used?

  def used? = connector&.oauth_tokens.present? || false

  # A fresh one-use token for the existing Google start, or nil where the link is spent or Google's start won't
  # take one (GoogleAccountStart.issue!).
  def start_token
    return unless live?

    owner = agent.user
    GoogleAccountStart.issue!(connector || make_connector, by: owner, issued_email: owner.email, expected_email: owner.email, agent_id: agent.id)
  rescue ActiveRecord::RecordNotFound, ActiveRecord::RecordInvalid, GoogleAccountStart::InvalidAddress
    nil
  end

  private
    def connector = agent.conversation&.mcp_servers&.find_by(name: NAME)

    def make_connector
      agent.conversation.mcp_servers.create!(**McpServer.gallery_attributes(:gmail), user: agent.user, name: NAME, enabled: false)
    end
end
