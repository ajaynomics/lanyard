module Workspaces
  # A workspace's own Kong AI Gateway endpoint and virtual key, managed by its
  # owner for both personal and shared workspaces. The key is write-only and
  # never rendered back to the browser.
  class KongGatewaysController < ApplicationController
    before_action { @workspace = Current.user.owned_workspaces.find(params[:workspace_id]) }

    def update
      changes = kong_gateway_params
      if changes[:kong_virtual_key].blank? && @workspace.kong_virtual_key.present?
        changes = changes.except(:kong_virtual_key)
      end

      if @workspace.update(changes)
        redirect_to @workspace, status: :see_other, notice: "#{@workspace} now uses its own Kong AI Gateway."
      else
        render "workspaces/show", status: :unprocessable_entity
      end
    end

    def destroy
      @workspace.clear_kong_gateway!
      redirect_to @workspace, status: :see_other, notice: "#{@workspace}'s Kong AI Gateway credentials were removed."
    end

    private
      def kong_gateway_params
        params.expect(workspace: %i[ kong_base_url kong_virtual_key ])
      end
  end
end
