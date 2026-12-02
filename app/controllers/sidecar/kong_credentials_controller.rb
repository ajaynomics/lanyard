module Sidecar
  # Resolves a workspace's own Kong AI Gateway credentials for a scoped agent
  # conversation when the sidecar dispatches a kong/* model request.
  class KongCredentialsController < PrivateController
    def create
      workspace = access.agent.workspace
      if workspace.kong_gateway_configured?
        render json: {
          configured: true,
          baseUrl: workspace.kong_base_url,
          apiKey: workspace.kong_virtual_key
        }
      else
        render json: { configured: false }
      end
    end
  end
end
