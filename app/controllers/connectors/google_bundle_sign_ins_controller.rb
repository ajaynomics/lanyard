# Starts one Google sign-in for Gmail, Calendar and Drive (McpServer::GoogleBundle).
# Google sends the person back to the connectors' callback (Connectors::CallbacksController).
class Connectors::GoogleBundleSignInsController < ApplicationController
  include WorkspaceScoped

  # Only ever to Google's own page: its address is a constant, and all this sign-in adds is the query after it.
  def create
    redirect_to "#{McpServer::GoogleBundle::SIGN_IN_PAGE}?#{sign_in_query}", allow_other_host: true
  rescue McpServer::Unreachable => problem
    redirect_to return_path, alert: problem.message, status: :see_other
  end

  private
    def sign_in_query
      McpServer::GoogleBundle.new(Current.user, Current.workspace).sign_in_query(session, return_to_setup: returning_to_setup?)
    end

    def return_path = returning_to_setup? ? setup_path : workspace_connectors_path(Current.workspace)

    # Exact match only: never pass a parameter to redirect_to or store it in session.
    def returning_to_setup? = params[:return_to] == setup_path
end
