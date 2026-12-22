# The install's AI gateway: one address and one key, held by the sidecar
# (agent/ai-gateway.mjs), never one per workspace. The workspaces listed in
# GATEWAY__WORKSPACE_IDS, and those an admin puts on it from the install's
# console (gateway_only), are client workspaces. Their agents use only the
# gateway's models, and no other workspace's agents use them, so a client's
# traffic never reaches the install's other providers and the gateway pays for
# no one else. The line is held where models are listed (Agent.models_for)
# and again at every model request (Sidecar::AccessesController).
module AiGateway
  PROVIDER = "gateway".freeze
  # Its Claude Opus: a client workspace's new agent starts on it when it has no
  # gateway model of its own, as the install's default is Opus.
  PREFERRED = "gateway/bedrock/claude-opus-5-5".freeze

  def self.route?(id) = id.to_s.split("/").first == PROVIDER

  # Whether this install offers any of the gateway's models (config/pi_durable.yml).
  def self.offered? = Agent.models.any? { route?(it) }

  def self.client?(workspace) = workspace.present? && (workspace.gateway_only? || workspace_ids.include?(workspace.id.to_s))

  def self.workspace_ids = DurableAssistants.config(:gateway, :workspace_ids, default: [])

  def self.header
    name = DurableAssistants.config(:gateway, :header, default: "apikey").to_s.strip.presence || "apikey"
    unless name.match?(/\A[a-z0-9-]{1,64}\z/i) && !name.downcase.in?(%w[ x-api-key authorization ])
      raise ArgumentError, "GATEWAY_HEADER must be a valid header name, never x-api-key or Authorization"
    end
    name
  end

  def self.invited?(email)
    clients = Workspace.where(gateway_only: true).or(Workspace.where(id: workspace_ids)) # tenancy-ok: every client workspace, to find the one the person was invited to
    Workspace::Invitation.approved.exists?(email: email.to_s.downcase, workspace: clients) # tenancy-ok: the invitations to the email the person just verified
  end

  # Whether a model is on this workspace's side of the line.
  def self.allows?(workspace, id) = route?(id) == client?(workspace)

  # Why a model request is refused, nil when it is on the workspace's side.
  def self.refusal(workspace, gateway:)
    return if gateway == client?(workspace)
    gateway ? "gateway_not_allowed" : "gateway_only"
  end

  # The model a new agent in this workspace starts on, given the one it would
  # have had: the same Claude model on this side of the line (Opus by the
  # gateway is Opus by the subscription), else this side's default.
  def self.counterpart(id, workspace)
    return id if allows?(workspace, id)
    offered = Agent.models_for(workspace)
    offered.find { it.split("/").last == id.to_s.split("/").last } ||
      (client?(workspace) ? PREFERRED.presence_in(offered) || offered.first : DurableAssistants.config(:pi_durable, :default_model))
  end
end
