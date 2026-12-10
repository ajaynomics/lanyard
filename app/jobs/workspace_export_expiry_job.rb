# An owner's export, gone a day after it was made (WorkspaceExportJob). One a
# newer export replaced is gone already, and the newer one keeps its own day.
class WorkspaceExportExpiryJob < ApplicationJob
  discard_on ActiveJob::DeserializationError

  def perform(workspace)
    workspace.export.purge unless workspace.export_ready?
  end
end
