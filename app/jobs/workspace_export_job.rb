# Zips a workspace for its owner (Workspace::Exportable), mails her its link
# where the install has mail, and lets the zip go a day later.
class WorkspaceExportJob < ApplicationJob
  queue_as :default

  def perform(workspace)
    workspace.export!
    WorkspaceExportExpiryJob.set(wait: Workspace::EXPORT_LASTS).perform_later(workspace)
    WorkspaceMailer.export_ready(workspace).deliver_later if ApplicationMailer.delivers?
  end
end
