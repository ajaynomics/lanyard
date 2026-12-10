module Agents
  # Everything the agent can do, in one list grouped by where it comes from,
  # with a switch on each for this agent alone, and a meter of how close it is
  # to the sidecar's limit. A connector's tools are switched off for every
  # agent on its own page (Connectors::ToolsController).
  class ToolsController < ApplicationController
    include AgentSettings

    # A self-serve workspace's tools are the install's to choose (Tool::Catalog::SELF_SERVE_OFF): no page to switch them.
    before_action { raise ActiveRecord::RecordNotFound if @agent.workspace.self_serve? }
    before_action :go_to_address, only: :index

    def index
      @connectors = @agent.conversation.connectors
    end

    def update
      name = params[:name]
      raise ActiveRecord::RecordNotFound, "No tool #{name}" unless switchable?(name)
      if @agent.switch_tool(name, params[:on] == "1")
        saved agent_section_path(@agent, :tools)
      else
        redirect_back_or_to agent_section_path(@agent, :tools), alert: @agent.errors.full_messages.to_sentence, status: :see_other
      end
    end

    private
      # One of the catalogue's tools, an ability, the canvas's, or a tool of a connector it uses.
      def switchable?(name)
        Tool::Catalog.names.include?(name) || Agent.capability_names.include?(name) ||
          (Tool::Catalog::CANVAS + Tool::Catalog::EMAIL).any? { it.tool_name == name } ||
          @agent.conversation.connectors.flat_map(&:listed_tools).any? { it.tool_name == name }
      end
  end
end
