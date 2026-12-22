# An agent in a workspace the install keeps on Concourse joins its
# organization, admitted, with no browser step, keyed by the agent's id
# (DurableAssistants::Concourse::Install.agent!). After its workspace's own
# call, never beside it (the same concurrency group).
class ConcourseEnrolJob < ApplicationJob
  limits_concurrency key: ->(agent) { agent.workspace }, group: "concourse_sync"
  discard_on ActiveJob::DeserializationError

  def perform(agent)
    workspace = agent.workspace
    # A delegated setup's agent is a local report, as for Campfire (Agent#enqueue_setup_jobs).
    return if agent.workspace_setup || !workspace.concourse_kept? || !(owner_sub = workspace.owner.concourse_sub)
    return if agent.concourse_agents.exists?(organization: workspace.concourse_home)

    # Room for "-<id>-abcd" within Concourse's 40 characters (ConcourseAgent::Join.handle_for).
    base = agent.name.parameterize.first(34 - agent.id.to_s.size).delete_suffix("-").presence || "agent"
    call = { workspace_id: workspace.id, agent_id: agent.id, name: agent.name, owner_sub: }
    # Bound there already but nothing held here: the credential was lost, so a new one under a new handle.
    credential = enrol(call, base) || install.agent!(**call, handle: "#{base}-#{agent.id}-#{SecureRandom.alphanumeric(4).downcase}", reissue: true)
    agent.concourse_agents.create!(**credential).check
  rescue DurableAssistants::Concourse::Client::Error => error
    Rails.error.report(error, handled: true, context: { agent_id: agent.id })
  end

  private
    def install = DurableAssistants::Concourse::Install

    # Two agents called Desk: the second takes its number.
    def enrol(call, base)
      install.agent!(**call, handle: base)
    rescue DurableAssistants::Concourse::Client::Error => error
      raise unless error.status == 409
      install.agent!(**call, handle: "#{base}-#{call[:agent_id]}")
    end
end
