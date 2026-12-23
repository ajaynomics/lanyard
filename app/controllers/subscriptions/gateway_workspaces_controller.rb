# An admin puts a workspace on the AI gateway's models alone, and takes it
# off them (gateway_only), beside those GATEWAY__WORKSPACE_IDS lists
# (AiGateway). Its agents move to the same model on the new side (Workspace).
# Only an admin reaches it (SubscriptionConsole).
class Subscriptions::GatewayWorkspacesController < ApplicationController
  include SubscriptionConsole

  # Not on an install that offers none of its models: a client workspace's agents would have none.
  before_action { raise ActiveRecord::RecordNotFound unless AiGateway.offered? }

  def create
    workspace = Workspace.find(params.expect(:workspace_id)) # tenancy-ok: an admin chooses any workspace
    Workspace.transaction do
      workspace.credentials.gateway.find_each do |credential|
        next unless credential.enabled_gateway_only?
        credential.update!(secret: credential.secret.merge("enabled_gateway_only" => false))
      end
      workspace.update!(gateway_only: true)
    end
    redirect_to subscriptions_path, status: :see_other, notice: "#{workspace}’s assistants now use the gateway’s models alone."
  end

  def destroy
    workspace = Workspace.find(params[:id]) # tenancy-ok: an admin chooses any workspace
    workspace.update!(gateway_only: false)
    redirect_to subscriptions_path, status: :see_other, notice: "#{workspace}’s assistants are off the gateway’s models."
  end
end
