# The files the person picked in Google's Picker, which Google has given the
# Drive connector, listed on its page (McpServer#pick).
class Connectors::PickedFilesController < ApplicationController
  include ConnectorPages

  def create
    connector = find_in_workspace(:mcp_servers, params[:connector_id])
    raise ActiveRecord::RecordNotFound, "#{connector} has no Picker" unless connector.picker

    connector.pick(params.expect(files: [ %i[ id name ] ]))
    redirect_to connector_page(connector), notice: "#{connector} can open the files you chose."
  end
end
