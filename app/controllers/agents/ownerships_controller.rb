module Agents
  # The person it is assigned to makes it theirs (Agent::Assignable#take);
  # anyone else finds no such thing.
  class OwnershipsController < ApplicationController
    include AgentSettings

    before_action { head :not_found unless @agent.assignee == Current.user }

    def create
      giver = @agent.workspace.owner
      if @agent.take(by: Current.user)
        redirect_to agent_page_path(@agent), status: :see_other, notice: "#{@agent} is yours now. #{giver} stays a member until you remove them."
      else
        redirect_to agent_page_path(@agent), status: :see_other, alert: @agent.errors.full_messages.to_sentence
      end
    end
  end
end
