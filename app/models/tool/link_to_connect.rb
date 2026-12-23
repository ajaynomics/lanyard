# A link for an agent's owner to connect one of their services or attach a
# computer of their own. The app sends it to the owner alone, by text to their
# confirmed phone, else by email from the install, not from her mailbox, where
# her mail tools would read it; and the model hears only where it went: never
# the link, which it could pass to anyone. It is a short token for the agent
# and that service (ConnectLinksController), so nothing is kept for it, and it
# opens only for her workspace's owner, signed in: on the one Connect button
# the chat offers (conversations/_empty), or on her computer's settings. The
# owner still signs in to the service themselves, so it asks no one first.
class Tool::LinkToConnect < Tool
  LASTS = 30.minutes
  COMPUTER = "computer"

  description "Send your owner a link to connect one of their services (such as gmail, calendar or drive), or to attach " \
    "a computer of their own (\"computer\"). The app texts it to their phone, or emails it, itself; you never see the link. " \
    "It opens only for them, signed in, and lasts 30 minutes. They sign in to the service themselves; you never see their password."
  argument :service, :string, min_length: 1, max_length: 40, description: "The service's short name, such as gmail, or computer."

  # Gallery entries one Connect button adds (config/connectors.yml): not a
  # mailbox, which asks for its server, nor one another replaces here
  # (McpServer.offered_gallery), nor one needing an app the install lacks,
  # nor in a self-serve workspace one it refuses (McpServer::SelfServe).
  def self.services(workspace)
    McpServer.offered_gallery.filter_map do |key, entry|
      next if entry[:imap] || (entry[:app] && !McpServer.instance_app?(entry[:app]))
      key.to_s unless workspace.mcp_servers.new(McpServer.gallery_attributes(key)).unavailable_in_self_serve?
    end
  end

  # Named apart from the links that lasted three days, so none of those opens.
  def self.purpose(service) = "connect_link_#{service}"

  # Short enough to text whole with words around it (SignedToken): a signed id was over 200 characters.
  def self.token(agent, service) = SignedToken.generate(purpose(service), agent.id, expires_in: LASTS)

  # The agent a live `token` was made for, for `service`; nil for one lapsed, changed or made for another service.
  def self.agent(token, service)
    id = SignedToken.verify(token, purpose(service))
    Agent.find_by(id: id) if id # tenancy-ok: the agent the link was signed for; its page checks the owner
  end

  def self.connected?(agent, service)
    thread = agent.conversation&.mcp_servers&.find_by(name: service)
    return thread.signed_in? && !thread.gmail_grant? && !thread.resignable_google_link? && !thread.outgrown_scope? if thread&.enabled?

    agent.workspace.mcp_servers.global.find_by(name: service)&.then { it.enabled? && it.signed_in? && !it.outgrown_scope? } || false
  end

  def refusal
    service = arguments["service"]
    if service == COMPUTER
      "A computer can't be attached here yet." if agent.workspace.self_serve?
    elsif !service.in?(self.class.services(agent.workspace))
      "There is no #{service} to connect here. You can send a link for: #{[ *self.class.services(agent.workspace), COMPUTER ].join(", ")}."
    elsif self.class.connected?(agent, service)
      "#{service} is already connected."
    end
  end

  def call(service:)
    raise Refusal, refusal if refusal
    { sent: send_to_owner(self.class.link(agent, service), service), expiresAt: LASTS.from_now.iso8601 }
  end

  # The link itself, for the owner's eyes only. Gmail, Calendar and Drive connect on her thread with no sign-in to the
  # app (Agent::GmailConnect); any other service, and any where that can't be, on the page the chat's button opens.
  def self.link(agent, service)
    google = Agent::GmailConnect.link_for(agent, service, lasts: LASTS)
    return google if google
    path = Rails.application.routes.url_helpers.connect_link_path(service, token(agent, service))
    URI.join(DurableAssistants.config(:app, :url).to_s, path).to_s
  end

  private
    def owner = agent.workspace.owner

    # By text where the owner's phone is confirmed and can be texted, as a Google start's link is
    # (Connectors::GoogleAccountStartsController#text_link); else by email.
    def send_to_owner(link, service)
      phone = owner.approval_phone&.then { it.number if it.textable? }
      if phone && textable?(phone)
        return "Sent the link to your phone" if agent.text(to: phone, body: link).present?
      end
      raise Refusal, "There is no phone or email to send it to." unless owner.email.present? && ApplicationMailer.delivers?
      WorkspaceMailer.connect_link(agent.workspace, link, subject: "Connect #{label(service)}", expires_at: LASTS.from_now).deliver_later
      "Sent the link to your email"
    rescue DurableAssistants::Carrier::Unconfirmed
      raise Refusal, "The text may not have gone. Ask your owner whether it came before sending another."
    end

    def textable?(phone)
      agent.texts_out? && Agent::PHONE_NUMBER.match?(agent.phone_number) && Agent::PHONE_NUMBER.match?(phone) &&
        !agent.workspace.barred_member(agent, [ phone ]) && !agent.texts_stopped?(phone)
    end

    def label(service)
      service == COMPUTER ? "a computer" : DurableAssistants.config(:connectors, :gallery, service.to_sym)&.dig(:label) || service
    end
end
