module Agents
  # Who the agent is: its instructions, saved by the person (or by the agent,
  # when asked, through change_yourself). Every saved version is kept.
  class InstructionsController < ApplicationController
    include AgentSettings
    # Not found for a self-serve owner (SettingsHelper#agent_sections).
    before_action { raise ActiveRecord::RecordNotFound if @agent.workspace.self_serve? }
    before_action :go_to_address, only: :show

    def show
    end

    def update
      if @agent.update(params.expect(agent: [ :instructions ]))
        redirect_to agent_section_path(@agent, :instructions), notice: "Saved. #{@agent} follows these from the next message.", status: :see_other
      else
        render :show, status: :unprocessable_entity
      end
    end
  end
end
