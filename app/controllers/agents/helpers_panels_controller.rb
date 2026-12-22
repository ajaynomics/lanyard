module Agents
  # One agent's Helpers panel alone (helpers/_panel), which its page
  # (Agents::HelpersController) fetches when a broadcast says it changed
  # (ListedInHelpersPanel).
  class HelpersPanelsController < ApplicationController
    include AgentSettings, Refetched
    hidden_in_self_serve

    def show
      return head :not_acceptable unless request.format.turbo_stream?
      @helpers = @agent.helpers.own
      @runs = @agent.workflow_runs
    end
  end
end
