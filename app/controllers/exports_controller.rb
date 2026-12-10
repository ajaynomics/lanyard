# An export's link (Workspace::Exportable), for its workspace's owner alone.
# Opening it downloads nothing, since link previews open links too: its
# button does (Exports::DownloadsController).
class ExportsController < ApplicationController
  def show
    @workspace = Workspace.find_export!(params[:id], by: Current.user)
  end
end
