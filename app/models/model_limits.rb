# What each model may do: words in its route, and "off" or the most it may
# think, e.g. { "fable" => "off", "opus" => "high" }. The install sets one
# (PI_DURABLE__MODEL_LIMITS), and so may a person, a workspace and an agent.
# For a model, the lowest of them that names it wins, and "off" anywhere is
# off. A person's own, which only an admin sets, stands in for the install's,
# so it may raise it for them; a workspace's and an agent's only narrow.
class ModelLimits
  # The thinking levels in order; "off" first, which as a limit means the model is.
  LEVELS = Agent::THINKING_LEVELS
  INVALID = "must name models by words in their routes, each \"off\" or a thinking level (#{LEVELS.join(", ")})".freeze

  def self.valid?(limits) = limits.is_a?(Hash) && limits.all? { |words, top| words.to_s.strip.present? && LEVELS.include?(top) }

  # An agent's, or a new one's in its workspace. The person is the workspace's
  # owner, whose the agents and their spending are.
  def self.for(workspace, agent = nil)
    new(install: DurableAssistants.config(:pi_durable, :model_limits, default: {}), person: workspace&.owner&.model_limits,
      workspace: workspace&.model_limits, agent: agent&.model_limits, paying: (agent || Agent.new(workspace: workspace) if workspace))
  end

  # Paying: the agent whose own model sign-in or key a model may run on.
  def initialize(install: {}, person: nil, workspace: nil, agent: nil, paying: nil)
    @install, @person, @workspace, @agent, @paying = install, person, workspace, agent, paying
  end

  # Whether a model may be chosen: one no limit turns off, GPT included ("gpt" => "off").
  def offers?(id) = top(id) != "off"

  # The levels of those a model has that its limit lets it think at.
  def levels(id, levels) = levels.select { clamp(id, it) == it }

  # The most a model may think, "off" when it may not run, nil when nothing limits it.
  def top(id)
    [ top_in(@person, id) || top_in(install_for(id), id), top_in(@workspace, id), top_in(@agent, id) ].compact.min_by { LEVELS.index(it) }
  end

  # A thinking level asked for, lowered to the model's top.
  def clamp(id, level)
    most = top(id)
    most && LEVELS.index(level).to_i > LEVELS.index(most) ? most : level
  end

  # Nearest gateway credential across the paying agent, workspace, and workspace owner,
  # sharing one owner-scoped query with `own_credential?` and `ModelCatalog`.
  def gateway_credential
    owned_credentials.find(&:gateway?)
  end

  def owned_credentials
    @owned_credentials ||= if @paying
      owners = [ @paying, @paying.workspace, @paying.workspace&.owner, (@paying.workspace&.owner&.personal_workspace if @paying.taken_at) ].uniq
      Credential.for_owners(owners)
    else
      []
    end
  end

  private
    # The install's "off" spares its own account. A model run on the agent's
    # own sign-in or key (Agent#thinking_credential_for), Claude or GPT, isn't
    # held to it; the install's thinking caps still are.
    def install_for(id)
      return @install unless top_in(@install, id) == "off" && Credential.kinds_for(id).any? && own_credential?(id)
      @install.to_h.select { |_, most| LEVELS.include?(most) && most != "off" }
    end

    def own_credential?(id)
      kinds = Credential.kinds_for(id)
      owned_credentials.any? { kinds.include?(it.kind) && it.serves_gateway_model?(id) }
    end

    # A value that is no level, set by hand in the install's JSON, counts as off.
    def top_in(limits, id)
      limits.to_h.filter_map { |words, most| (LEVELS.include?(most) ? most : "off") if id.to_s.downcase.include?(words.to_s.downcase) }
        .min_by { LEVELS.index(it) }
    end
end
