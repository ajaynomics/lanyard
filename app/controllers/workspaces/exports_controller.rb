module Workspaces
  # Its owner asks for her export (Workspace::Exportable), made in the
  # background. For anyone else it is not found.
  class ExportsController < ApplicationController
    def create
      workspace = Current.user.owned_workspaces.find(params[:workspace_id])
      WorkspaceExportJob.perform_later(workspace)
      redirect_to workspace, status: :see_other, notice: "Your export is on its way. Its link will be here, and in your email, for 24 hours."
    end
  end
end
