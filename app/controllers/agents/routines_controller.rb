module Agents
  # The person pauses, resumes or deletes a routine, or cancels a one-off, in
  # the agent's settings; the agent adds them when asked (Tool::AddRoutine).
  class RoutinesController < ApplicationController
    include AgentSettings
    # Not found for a self-serve owner (SettingsHelper#agent_sections).
    before_action { raise ActiveRecord::RecordNotFound if @agent.workspace.self_serve? }
    before_action :go_to_address, only: :index

    before_action :set_routine, only: %i[ update destroy ]

    def index
    end

    def update
      @routine.update!(paused_at: params.expect(routine: [ :paused ])[:paused] == "1" ? Time.current : nil)
      redirect_to agent_section_path(@agent, :routines), notice: @routine.paused? ? "Paused." : "Resumed. Next: #{l(@routine.next_run_at.in_time_zone(@agent.time_zone), format: :long)}."
    end

    def destroy
      @routine.destroy!
      redirect_to agent_section_path(@agent, :routines), notice: @routine.once? ? "Cancelled." : "Deleted."
    end

    private
      def set_routine
        @routine = @agent.routines.find(params[:id])
      end
  end
end
