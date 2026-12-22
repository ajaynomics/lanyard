# A protected launcher may prepare this card, but only the workspace owner can
# authorize it. Nothing from the sidecar may open, decide or withdraw it.
class Approval::ToolEnable
  KIND = "enable_setup_tools"
  TASK = "setup-tools-approval"
  TOOLS = %w[ make_workspace make_agent move_agent invite_to_workspace ].freeze
  REQUEST_ID = /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/
  STALE = "The approved tool change is no longer current. No tools were changed."

  def self.open!(workspace:, agent_id:, owner:, request_id:)
    raise Invocation::Conflict unless request_id.is_a?(String) && REQUEST_ID.match?(request_id)

    workspace.with_lock do
      raise Invocation::NotTheApprover unless workspace.memberships.owner.exists?(user: owner) && Admission.admits?(owner.email)
      agent = workspace.agents.find(agent_id)
      card = agent.conversation.invocations.find_or_initialize_by(task_id: TASK, call_id: request_id)
      action = new(card)
      if card.new_record?
        action.prepare!(owner)
      elsif !card.tool_enable? || !action.recorded_for?(owner)
        raise Invocation::Conflict
      end
      card
    end
  end

  def initialize(invocation)
    @invocation = invocation
  end

  def title = "Enable setup tools for #{arguments.fetch("agent")}?"

  def details
    { "workspace" => arguments.fetch("workspace"), "enable" => arguments.fetch("tools").map(&:humanize) }
  end

  def receipt
    { "approved by" => @invocation.approval.decided_by.to_s, "agent" => arguments.fetch("agent"),
      "before" => arguments.fetch("before").map(&:humanize), "after" => arguments.fetch("after").map(&:humanize) }
  end

  def permitted_approver?(person)
    person && person.id == arguments["owner_id"] && workspace.id == arguments["workspace_id"] &&
      workspace.memberships.owner.exists?(user: person) && Admission.admits?(person.email)
  end

  def current?
    @invocation.expires_at&.future? && intact? && allowed_tools? && arguments == snapshot(workspace.owner)
  end

  def decide!(by:, decision:, version: nil)
    @invocation.with_lock do
      raise Invocation::Conflict unless @invocation.answerable?
      raise Invocation::NotTheApprover unless permitted_approver?(by)
      if decision == "approve"
        raise Invocation::StaleApproval unless current? && Invocation::Card.new(@invocation).current?(version)
      end
      @invocation.create_approval!(decision: decision, decided_by: by)
      @invocation.update!(state: decision == "approve" ? :approved : :denied)
    end
    ToolEnableJob.perform_later(@invocation) if decision == "approve"
  end

  def apply!
    @invocation.with_lock do
      next unless @invocation.approved?

      approval = @invocation.approval
      if approval&.decision == "approve" && permitted_approver?(approval.decided_by) && current?
        apply_tools!
      else
        @invocation.update!(state: :failed, error: STALE)
      end
    end
  end

  def prepare!(owner)
    raise Invocation::Conflict unless allowed_tools? && install.present? && (TOOLS - agent.tool_names).any?

    @invocation.assign_attributes(tool_name: KIND, state: :awaiting_person, arguments: snapshot(owner), expires_at: Invocation::WAIT.from_now.change(usec: 0))
    @invocation.digest = signer.generate(fingerprint)
    @invocation.save!
  end

  def recorded_for?(owner)
    intact? && arguments.values_at("owner_id", "workspace_id", "agent_id", "install") == [ owner.id, workspace.id, agent.id, install ]
  end

  private
    def arguments = @invocation.arguments
    def agent = @invocation.agent
    def workspace = agent.workspace
    def install = DurableAssistants.config(:app, :url).presence

    # #current? just matched the agent's tools to the card's "before", so
    # switching on what is missing makes them its "after".
    def apply_tools!
      # A failed switch rolls back its own write and all prior switches and
      # revisions before the decision is marked as failed.
      @invocation.transaction(requires_new: true) do
        TOOLS.each do |name|
          next if agent.tool_names.include?(name)
          raise ActiveRecord::RecordInvalid, agent unless agent.switch_tool(name, true)
        end
        @invocation.succeeded!
      end
    rescue ActiveRecord::RecordInvalid
      @invocation.reload.update!(state: :failed, error: STALE)
    end

    def allowed_tools?
      !@invocation.conversation.archived? && agent.conversation == @invocation.conversation && TOOLS.all? do |name|
        Tool::Catalog.find(name)&.available_to?(agent) && !agent.tool_off?(name)
      end
    end

    def snapshot(owner)
      before = agent.tool_names.sort
      { "install" => install, "workspace_id" => workspace.id, "workspace" => workspace.name,
        "owner_id" => owner&.id, "agent_id" => agent.id, "agent" => agent.name,
        "agent_version" => agent.updated_at.iso8601(6), "tools" => TOOLS,
        "before" => before, "after" => (before | TOOLS).sort }
    end

    def signer = Rails.application.message_verifier("setup-tools-approval")

    def fingerprint
      Agent::Canonical.digest("conversation_id" => @invocation.conversation_id, "request_id" => @invocation.call_id,
        "expires_at" => @invocation.expires_at.to_i, "arguments" => arguments)
    end

    def intact? = signer.verified(@invocation.digest) == fingerprint
end
