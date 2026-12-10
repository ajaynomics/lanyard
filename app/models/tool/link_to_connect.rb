# A link the agent sends her owner, by text or email, to connect one of their
# services or attach a computer of their own. It is a short token for the
# agent and that service (ConnectLinksController), so nothing is kept for it, and it
# opens only for her workspace's owner, signed in: on the one Connect button
# the chat offers (conversations/_empty), or on her computer's settings. The
# owner still signs in to the service themselves, so it asks no one first.
class Tool::LinkToConnect < Tool
  LASTS = 3.days
  COMPUTER = "computer"

  description "Get a link for your owner to connect one of their services (such as gmail, calendar or drive), or to attach " \
    "a computer of their own (\"computer\"). Send it to them yourself by text or email. It opens only for them, signed in, " \
    "and lasts 3 days. They sign in to the service themselves; you never see their password."
  argument :service, :string, min_length: 1, max_length: 40, description: "The service's short name, such as gmail, or computer."

  # Gallery entries one Connect button adds (config/connectors.yml): not a
  # mailbox, which asks for its server, nor one needing an app the install
  # lacks, nor in a self-serve workspace one it refuses (McpServer::SelfServe).
  def self.services(workspace)
    DurableAssistants.config(:connectors, :gallery, default: {}).filter_map do |key, entry|
      next if entry[:imap] || (entry[:app] && !McpServer.instance_app?(entry[:app]))
      key.to_s unless workspace.mcp_servers.new(McpServer.gallery_attributes(key)).unavailable_in_self_serve?
    end
  end

  def self.purpose(service) = "connect_#{service}"

  # Short enough to text whole with words around it (SignedToken): a signed id was over 200 characters.
  def self.token(agent, service) = SignedToken.generate(purpose(service), agent.id, expires_in: LASTS)

  # The agent a live `token` was made for, for `service`; nil for one lapsed, changed or made for another service.
  # A link sent as her signed id, before links were short, still opens while it lasts: drop that after one deploy.
  def self.agent(token, service)
    id = SignedToken.verify(token, purpose(service))
    return Agent.find_by(id: id) if id # tenancy-ok: the agent the link was signed for; its page checks the owner
    Agent.find_signed(token, purpose: "connect_#{service}") # tenancy-ok: the signed id is the old link's whole claim
  end

  def refusal
    service = arguments["service"]
    if service == COMPUTER
      "A computer can't be attached here yet." if agent.workspace.self_serve?
    elsif !service.in?(self.class.services(agent.workspace))
      "There is no #{service} to connect here. You can send a link for: #{[ *self.class.services(agent.workspace), COMPUTER ].join(", ")}."
    elsif agent.workspace.mcp_servers.global.find_by(name: service)&.signed_in?
      "#{service} is already connected."
    end
  end

  def call(service:)
    raise Refusal, refusal if refusal
    token = self.class.token(agent, service)
    path = Rails.application.routes.url_helpers.connect_link_path(service, token)
    { link: URI.join(DurableAssistants.config(:app, :url).to_s, path).to_s, expiresAt: LASTS.from_now.iso8601 }
  end
end
