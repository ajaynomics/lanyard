# What an agent's settings sections share: the agent, reached through the
# workspace (opened from a link, through any of the person's), or at its
# address (config/routes.rb), and the settings layout.
module AgentSettings
  extend ActiveSupport::Concern

  included do
    layout "settings"
    before_action { @agent = params[:handle] ? find_agent_by_address : find_in_workspace(:agents, params[:agent_id]) }
  end

  private
    # A section's page is under its agent's address, as the agent's own page is: an old link, by its id, is sent
    # there for good. Its forms still post to /agents/:id.
    def go_to_address
      address = helpers.agent_address(request.fullpath, @agent)
      redirect_to address, status: :moved_permanently unless address == request.fullpath
    end
end
