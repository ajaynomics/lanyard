module Agents
  # One agent's Helpers panel: its helpers working in the background and its
  # workflows' runs, then those that ended lately (helpers/_panel). Every
  # agent's is HelpersController.
  class HelpersController < ApplicationController
    include AgentSettings
    # Not found for a self-serve owner (SettingsHelper#agent_sections).
    before_action { raise ActiveRecord::RecordNotFound if @agent.workspace.self_serve? }
    before_action :go_to_address, only: :index

    def index
      @helpers = @agent.helpers.own
      @runs = @agent.workflow_runs
    end
  end
end
