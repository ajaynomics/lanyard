module Agents
  # The agent's own number for texts, in its Channels (docs/phone.md). Blank
  # takes it away.
  class PhoneNumbersController < ApplicationController
    include AgentSettings

    before_action { head :not_found unless DurableAssistants::Voipms.configured?(@agent.voipms_account) }

    def update
      if @agent.workspace.self_serve?
        redirect_to agent_section_path(@agent, :channels), alert: "In a self-serve workspace, an agent’s number is given by the install."
      elsif @agent.update(params.expect(agent: %i[ phone_number ]))
        saved agent_section_path(@agent, :channels)
      else
        redirect_to agent_section_path(@agent, :channels), alert: @agent.errors.full_messages.to_sentence
      end
    end
  end
end
