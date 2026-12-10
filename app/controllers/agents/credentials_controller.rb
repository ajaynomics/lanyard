module Agents
  # One agent's own model sign-ins and keys (Credential), for its workspace's
  # owner alone: it runs on one before its workspace's and the install's
  # (Agent#thinking_credential_for). The workspace's page, for one agent
  # (Workspaces::CredentialsController); for anyone else it is not found.
  class CredentialsController < Workspaces::CredentialsController
    before_action :go_to_address, only: :index

    private
      def set_owner
        @owner = @agent = params[:handle] ? find_agent_by_address : find_in_workspace(:agents, params[:agent_id])
        raise ActiveRecord::RecordNotFound unless @agent.workspace.owner == Current.user && !@agent.workspace.self_serve?
      end

      # Its page is under its agent's address, as its other sections are (AgentSettings).
      def go_to_address
        address = helpers.agent_address(request.fullpath, @agent)
        redirect_to address, status: :moved_permanently unless address == request.fullpath
      end

      def saved(credential) = "Saved. #{@agent.name} uses your #{credential.name} from the next message."
  end
end
