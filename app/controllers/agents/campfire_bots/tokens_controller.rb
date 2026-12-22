module Agents
  module CampfireBots
    # A new webhook address: the old one stops working at once.
    class TokensController < ApplicationController
      # Not found on an install without Campfire (APP__CAMPFIRE).
      before_action { raise ActiveRecord::RecordNotFound unless DurableAssistants::Campfire.on? }

      def create
        agent = find_in_workspace(:agents, params[:agent_id])
        if (agent.campfire_bot or raise ActiveRecord::RecordNotFound).renew_webhook
          redirect_to agent_section_path(agent, :channels), notice: "New webhook address, and Campfire has it."
        else
          redirect_to agent_section_path(agent, :channels), notice: "New webhook address. Give it to Campfire; the old one no longer works."
        end
      rescue DurableAssistants::Campfire::Error => error
        Rails.error.report(RuntimeError.new("Campfire webhook renewal failed (#{error.class.name})"), handled: true, context: { agent_id: agent.id })
        redirect_to agent_section_path(agent, :channels), alert: "New webhook address, but Campfire wasn’t told: #{error.message}"
      end
    end
  end
end
