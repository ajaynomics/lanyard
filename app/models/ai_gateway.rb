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

  def self.own_gateway_route?(id) = id.to_s.split("/").first == Credential::OWN_GATEWAY_PROVIDER

  # Whether this install offers any of the gateway's models (config/pi_durable.yml).
  def self.offered? = Agent.models.any? { route?(it) }

  # A workspace confined to the install's AI gateway (gateway/*), via GATEWAY__WORKSPACE_IDS
  # or an admin's gateway_only flag (including pre-existing admin-confined offices).
  def self.install_client?(workspace)
    workspace.present? && (workspace_ids.include?(workspace.id.to_s) ||
      (workspace.gateway_only? && !own_gateway_only?(workspace)))
  end

  def self.client?(workspace) = install_client?(workspace)

  # A workspace confined to its own gateway credential (own-gateway/*): active when a
  # workspace gateway saved with confinement tracking exists on a gateway_only workspace.
  # Pre-existing offices (gateway_only: false, or admin-confined offices with legacy rows)
  # are left unchanged on deploy.
  def self.own_gateway_only?(workspace)
    return false unless workspace.present? && workspace.gateway_only? && !workspace_ids.include?(workspace.id.to_s)
    secret = workspace.credentials.gateway.thinking.first&.secret
    secret.is_a?(Hash) && secret.key?("enabled_gateway_only")
  end

  # Whether saving the workspace's own gateway turned `gateway_only` on (as opposed to an admin).
  def self.own_gateway_enabled_only?(workspace)
    own_gateway_only?(workspace) && workspace.credentials.gateway.thinking.first&.enabled_gateway_only? == true
  end

  # Confined to either the install's AI gateway or the workspace's own AI gateway.
  def self.confined?(workspace) = install_client?(workspace) || own_gateway_only?(workspace)

  # Live OpenAI phone calls and OpenAI voicemail transcription are off for any
  # gateway-confined office, or any assistant whose office, owner, personal
  # office (when taken over), or own credentials include a saved gateway
  # (whether saved before or after this release, even with gateway_only off).
  def self.blocks_openai_voice?(agent)
    return false unless agent&.workspace
    confined?(agent.workspace) || Credential.for_owners(agent.credential_owners).any?(&:gateway?)
  end

  def self.workspace_ids = DurableAssistants.config(:gateway, :workspace_ids, default: [])

  def self.header
    name = DurableAssistants.config(:gateway, :header, default: "apikey").to_s.strip.presence || "apikey"
    unless name.match?(/\A[a-z0-9-]{1,64}\z/i) && !name.downcase.in?(%w[ x-api-key authorization ])
      raise ArgumentError, "GATEWAY_HEADER must be a valid header name, never x-api-key or Authorization"
    end
    name
  end

  def self.invited?(email)
    own_gateway_only_ids = Workspace.where(gateway_only: true).select { own_gateway_enabled_only?(it) }.map(&:id) # tenancy-ok: exclude self-enabled own-gateway workspaces from install-client invitations
    clients = Workspace.where(gateway_only: true).where.not(id: own_gateway_only_ids).or(Workspace.where(id: workspace_ids)) # tenancy-ok: every install-client workspace, to find the one the person was invited to
    Workspace::Invitation.approved.exists?(email: email.to_s.downcase, workspace: clients) # tenancy-ok: the invitations to the email the person just verified
  end

  # Whether a model is on this workspace's side of the line.
  def self.allows?(workspace, id)
    return own_gateway_route?(id) if own_gateway_only?(workspace)
    route?(id) == client?(workspace)
  end

  # Why a model request is refused, nil when it is on the workspace's side.
  def self.refusal(workspace, gateway:, model: nil)
    if own_gateway_only?(workspace)
      return "gateway_not_allowed" if gateway
      return "gateway_only" unless model && own_gateway_route?(model)
      return nil
    end
    return if gateway == client?(workspace)
    gateway ? "gateway_not_allowed" : "gateway_only"
  end

  # The model a new agent in this workspace starts on, given the one it would
  # have had: the same Claude model on this side of the line (Opus by the
  # gateway is Opus by the subscription), else this side's default.
  def self.counterpart(id, workspace)
    offered = Agent.models_for(workspace)
    if own_gateway_only?(workspace)
      return id if own_gateway_route?(id) && offered.include?(id)
      verified = workspace.credentials.gateway.thinking.first&.verified_gateway_model
      verified_route = "#{Credential::OWN_GATEWAY_PROVIDER}/#{verified}" if verified
      return verified_route if verified_route && offered.include?(verified_route)
      return offered.grep(/claude/i).first || offered.first
    end
    return id if allows?(workspace, id) && !(own_gateway_route?(id) && !offered.include?(id))
    offered.find { it.split("/").last == id.to_s.split("/").last } ||
      (client?(workspace) ? PREFERRED.presence_in(offered) || offered.first : DurableAssistants.config(:pi_durable, :default_model))
  end

  # The model a new agent in this workspace starts on. Where the workspace or its owner has a gateway of their own
  # (Credential), a Claude model that nothing of theirs runs would think on the install's plan: it starts on the
  # gateway's own instead (own-gateway/…): the verified model first when known, else the same model if the gateway
  # lists it, else the fixed route of its family (config/gateway-models.json), else its first by name.
  def self.starting_model(id, workspace)
    id = counterpart(id, workspace)
    return id if own_gateway_only?(workspace)
    return id unless workspace && Credential::CLAUDE.include?(id.to_s.split("/").first)
    listed = Agent.models_for(workspace).select { own_gateway_route?(it) }
    return id if listed.none? || Credential.for_owners([ workspace, workspace.owner ]).any? { it.runs?(id) }
    verified = Credential.for_owners([ workspace, workspace.owner ]).find(&:gateway?)&.verified_gateway_model
    verified_route = "#{Credential::OWN_GATEWAY_PROVIDER}/#{verified}" if verified
    return verified_route if verified_route && listed.include?(verified_route)
    name = id.split("/").last
    fixed = Credential::GATEWAY_MODELS.values.select { it.start_with?(name[/\Aclaude-[a-z]+/].to_s) }
    [ name, *fixed ].filter_map { |wanted| listed.find { it.split("/").last == wanted } }.first ||
      listed.grep(/claude/).min || listed.min
  end
end
