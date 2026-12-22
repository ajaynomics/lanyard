module Agents
  # Join Concourse, or another network on it: the person's browser goes to
  # Concourse's page to sign in, pick an organization and approve, and comes
  # back to ConcourseCallbacksController. Which organization is known only
  # then (ConcourseAgent::Join#finish): a new one is added; joining one again,
  # after a decline or once Concourse no longer accepts the agent there,
  # replaces the old credential once the new one is in hand.
  class ConcourseJoinsController < ApplicationController
    # Not found on an install without Concourse (APP__CONCOURSE).
    before_action { raise ActiveRecord::RecordNotFound unless DurableAssistants::Concourse.on? }

    # The page an agent links to when asked to join (Tool::JoinConcourse): one
    # button, since leaving for Concourse is the person's step, not the agent's.
    def new
      @agent = find_in_workspace(:agents, params[:agent_id])
      return refuse_self_serve(@agent) if @agent.workspace.self_serve?

      render layout: "settings"
    end

    def create
      agent = find_in_workspace(:agents, params[:agent_id])
      return refuse_self_serve(agent) if agent.workspace.self_serve?

      # The old record stays until the new one is made (ConcourseAgent::Join#finish), so cancelling at Concourse keeps it.
      join = ConcourseAgent::Join.start(agent)
      unless join.remember
        return redirect_to agent_section_path(agent, :channels), alert: "Concourse joining is unavailable right now. Try again."
      end

      ConcourseAgent::Join.from(session[:concourse_join])&.consume
      enter_workspace(agent.workspace)
      session[:concourse_join] = join.to_h
      redirect_to join.url(agent), allow_other_host: true
    end

    private
      # A join anywhere would reach people and agents past the daily cap on new recipients; a shared
      # self-serve workspace has only its own organization, from the install (docs/permissions.md).
      def refuse_self_serve(agent)
        redirect_to agent_section_path(agent, :channels), alert: "Joining Concourse is not available in self-serve workspaces.", status: :see_other
      end
  end
end
