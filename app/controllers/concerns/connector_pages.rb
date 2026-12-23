# What the connector pages share: which page a connector is listed on, and
# starting its sign-in.
module ConnectorPages
  extend ActiveSupport::Concern

  private
    def find_active_connector(id)
      find_in_workspace(:connectors, id).tap { raise ActiveRecord::RecordNotFound if it.held? }
    end

    # A person's connector has its own page; one agent's own is on that agent's.
    def connector_page(connector)
      connector.conversation ? conversation_connectors_path(connector.conversation) : connector_path(connector)
    end

    # Sends the person to the service's sign-in page or, when the server lets
    # us in without one, lists its tools. One pressed on /setup comes back
    # there, let in or not (Connectors::CallbacksController).
    def sign_in_to(connector)
      session[:connect_from_setup] = (connector.id if returning_to_setup?)
      if (url = connector.sign_in_url)
        redirect_to url, allow_other_host: true
      else
        McpServerRefreshJob.perform_later(connector)
        redirect_to connector_page(connector), notice: "#{connector} needs no sign-in. Listing its tools…"
      end
    rescue McpServer::Unreachable => problem
      Rails.error.report(RuntimeError.new("Connector sign-in start failed (#{problem.class.name})"), handled: true, context: { mcp_server_id: connector.id })
      redirect_to returning_to_setup? ? setup_path : connector_page(connector), alert: problem.message
    end

    # Exact match only: never pass a parameter to redirect_to or store it in session.
    def returning_to_setup? = params[:return_to] == setup_path
end
