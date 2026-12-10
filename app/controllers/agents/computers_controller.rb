module Agents
  # The agent's computer, in its settings: the kind, on or off, and the notes
  # file. Each change saves as it is made.
  class ComputersController < ApplicationController
    include AgentSettings
    # Not found for a self-serve owner (SettingsHelper#agent_sections).
    before_action { raise ActiveRecord::RecordNotFound if @agent.workspace.self_serve? }
    before_action :go_to_address, only: :show

    def show
    end

    def update
      computer = @agent.computer || @agent.build_computer
      attributes = params.expect(computer: %i[ provider state notes_file ssh_host ssh_port ssh_user folder ssh_guest_screen ssh_screen_display ssh_screen_port ])
      kind = attributes.fetch(:provider, computer.provider)
      attributes = attributes.except(:ssh_host, :ssh_user, :folder) if kind == Computer::ConfiguredSsh::KIND
      if kind == "ssh"
        if params[:computer].key?(:ssh_port) && !attributes.key?(:ssh_port)
          return redirect_to agent_section_path(@agent, :computer), alert: "SSH port must be a whole number from 1 to 65535."
        end
      else
        attributes = attributes.except(:ssh_port, :ssh_guest_screen, :ssh_screen_display, :ssh_screen_port)
        attributes[:ssh_guest_screen] = false if computer.ssh_guest_screen?
      end
      if computer.update(attributes)
        saved agent_section_path(@agent, :computer)
      else
        redirect_to agent_section_path(@agent, :computer), alert: computer.errors.full_messages.to_sentence
      end
    end
  end
end
