module Agents
  # Its owner's alone (Agent::Assignable); anyone else finds no such thing.
  class AssignmentsController < ApplicationController
    include AgentSettings

    before_action { head :not_found unless @agent.owned_by?(Current.user) }

    def create
      if @agent.assign_to(params.expect(assignment: [ :email ])[:email], by: Current.user)
        enter_workspace @agent.workspace
        redirect_to agent_page_path(@agent), status: :see_other, notice: "Assigned #{@agent} to #{@agent.assignee}."
      else
        redirect_to agent_page_path(@agent), status: :see_other, alert: @agent.errors.full_messages.to_sentence
      end
    end

    def destroy
      assignee = @agent.assignee
      @agent.unassign(by: Current.user)
      redirect_to agent_page_path(@agent), status: :see_other, notice: ("Unassigned #{assignee} from #{@agent}." if assignee)
    end
  end
end
