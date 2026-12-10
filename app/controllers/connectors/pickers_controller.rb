# Google's Picker on a Drive connector's page (McpServer#picker) runs in the
# browser on the connector's own Google sign-in, so only the person who
# added the connector (Current.user.mcp_servers) opens it, and the access
# token is never kept by the browser.
class Connectors::PickersController < ApplicationController
  def create
    connector = find_in_workspace(:mcp_servers, params[:connector_id])
    raise ActiveRecord::RecordNotFound, "#{connector} has no Picker" unless connector.picker

    no_store
    render json: { token: McpServer::Google.new(connector).picker_token }
  rescue McpServer::Unreachable, DurableAssistants::Google::Error => problem
    render json: { error: problem.message }, status: :unprocessable_entity
  end
end
