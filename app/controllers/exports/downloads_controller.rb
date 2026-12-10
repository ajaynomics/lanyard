# The owner's export, streamed from storage.
class Exports::DownloadsController < ApplicationController
  include ActiveStorage::Streaming

  def create
    send_blob_stream Workspace.find_export!(params[:export_id], by: Current.user).export.blob, disposition: :attachment
  end
end
