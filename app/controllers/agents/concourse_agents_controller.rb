module Agents
  # Taking the agent off one Concourse network, from its Channels page:
  # Concourse retires it there, then its credential is forgotten
  # (ConcourseAgent#disconnect). Joining is Agents::ConcourseJoinsController.
  class ConcourseAgentsController < ApplicationController
    # Not found on an install without Concourse (APP__CONCOURSE).
    before_action { raise ActiveRecord::RecordNotFound unless DurableAssistants::Concourse.on? }
    def destroy
      agent = find_in_workspace(:agents, params[:agent_id])
      concourse_agent = agent.concourse_agents.find(params[:id])
      # Named by its network only where there is more than one.
      where = agent.concourse_agents.many? ? concourse_agent.organization : "Concourse"
      concourse_agent.disconnect
      redirect_to agent_section_path(agent, :channels), notice: "#{agent} is no longer on #{where}.", status: :see_other
    rescue DurableAssistants::Concourse::Client::Error => problem
      unless problem.reason == "not_a_connected_agent"
        Rails.error.report(RuntimeError.new("Concourse agent disconnect failed (#{problem.class.name})"), handled: true,
          context: { agent_id: agent.id, reason: problem.reason })
      end
      redirect_to agent_section_path(agent, :channels), alert: "#{agent} is still on #{where}: #{problem.message}#{" Try again." unless problem.reason == "not_a_connected_agent"}", status: :see_other
    end
  end
end
