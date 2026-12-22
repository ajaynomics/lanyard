module Workspaces
  # Its owner asks for her export (Workspace::Exportable), made in the
  # background. For anyone else it is not found. What happens next is said
  # beside the button (workspaces/_export), not in a toast that goes in
  # seconds: emailed where the install sends mail (WorkspaceExportJob).
  class ExportsController < ApplicationController
    EMAILED = "We'll email it to you. Its link will be here too, for 24 hours.".freeze
    NOT_EMAILED = "Its link will be here when it's made, for 24 hours. Reload this page in a minute.".freeze

    def create
      workspace = Current.user.owned_workspaces.find(params[:workspace_id])
      WorkspaceExportJob.perform_later(workspace)
      redirect_to workspace, status: :see_other, flash: { export_asked: ApplicationMailer.delivers? ? EMAILED : NOT_EMAILED }
    end
  end
end
