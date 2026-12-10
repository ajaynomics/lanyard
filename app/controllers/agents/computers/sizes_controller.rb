module Agents
  module Computers
    # The agent's own Sprite size (Computer::Size), over its workspace's and
    # within the install's maximum. Only the owner of its workspace sets it;
    # for anyone else it is not there.
    class SizesController < ApplicationController
      include AgentSettings
      # Not found for a self-serve owner (SettingsHelper#agent_sections).
      before_action { raise ActiveRecord::RecordNotFound if @agent.workspace.self_serve? }
      before_action { head :not_found unless @agent.owned_by?(Current.user) && @agent.computer&.sprites? }

      def update
        computer = @agent.computer
        if computer.update(params.expect(computer: %i[ cpus memory_mib disk_mib ]))
          saved agent_section_path(@agent, :computer)
        else
          redirect_to agent_section_path(@agent, :computer), alert: computer.errors.full_messages.to_sentence
        end
      end
    end
  end
end
