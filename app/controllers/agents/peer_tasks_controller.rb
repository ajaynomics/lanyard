module Agents
  # The agent's Concourse tasks still open: the requests it sent that others
  # have yet to settle, and peers' requests it has yet to answer. Read only;
  # the agent settles its own with its concourse_ tools.
  class PeerTasksController < ApplicationController
    include AgentSettings
    before_action :go_to_address, only: :index

    def index
      @identities = @agent.concourse_agents.order(:id)
      @identity = @identities.find_by(id: params[:identity]) if params[:identity].present?
      open_tasks = (@identity ? @identity.tasks : @agent.current_peer_tasks).open
        .includes(:conversation, :concourse_agent).order(created_at: :desc).to_a
      @outbound_groups = open_tasks.select { it.direction == "outbound" }.group_by(&:outbound_bucket)
      @inbound_tasks = open_tasks.select { it.direction == "inbound" }
    end
  end
end
