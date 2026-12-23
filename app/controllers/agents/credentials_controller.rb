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

      def saved(credential) = credential.saved_for(@agent)

      def removed(credential)
        return "Removed your #{credential.phrase}." unless credential.gateway?
        if AiGateway.own_gateway_only?(@agent.workspace)
          "Removed your gateway. #{@agent.name} now uses your office’s gateway."
        elsif AiGateway.confined?(@agent.workspace)
          "Removed your gateway. This office stays on gateway models only."
        else
          "Removed your gateway. #{@agent.name} now runs on Acorn’s AI again, from the next message."
        end
      end

      def own_gateway_enables_confinement? = false

      def current_model_for_gateway = @agent.model

      def snapshot_previous_models
        carried = @agent.credentials.gateway.thinking.first&.secret
        prior = carried.is_a?(Hash) && carried["previous_models"].is_a?(Hash) ? carried["previous_models"].dup : {}
        prior[@agent.id.to_s] ||= @agent.model unless AiGateway.own_gateway_route?(@agent.model)
        prior
      end

      def activate_gateway(credential)
        verified = credential.verified_gateway_model
        return unless verified
        @agent.update!(model: "#{Credential::OWN_GATEWAY_PROVIDER}/#{verified}")
      end

      def deactivate_gateway(previous_models, lift_confinement: false)
        restore_agent_model(@agent, previous_models&.dig(@agent.id.to_s))
      end
  end
end
