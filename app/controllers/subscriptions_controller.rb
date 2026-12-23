# The owner console for the agents' subscriptions: Claude's, ChatGPT's and
# Google AI Ultra plan's, one grant each for this app, held encrypted by the
# sidecar, never seen by Rails; and beside them the Claude API key
# (Subscriptions::KeysController).
# Only an admin (ACCESS__ADMINS, config/access.yml) may connect them.
class SubscriptionsController < ApplicationController
  include SubscriptionConsole

  layout "settings"

  # Anyone else finds their workspace's own sign-ins and keys here instead (Workspaces::CredentialsController).
  skip_before_action :require_admin, only: :index
  before_action :send_others_to_their_own, only: :index

  def index
    @subscriptions = Subscription.all
    @api_keys = ApiKey.all
    @lent = Workspace.where(install_sign_in: true).order(:id) + Agent.where(install_sign_in: true).order(:id) # tenancy-ok: an admin sees whom the install lends its sign-in, across the install
    @gateway_workspaces = Workspace.where(gateway_only: true).order(:id).reject { AiGateway.own_gateway_enabled_only?(it) } # tenancy-ok: an admin sees every workspace it put on the install gateway
  end

  def destroy
    subscription = Subscription.find(params[:provider])
    subscription.disconnect(params.expect(:version))
    redirect_to subscriptions_path, notice: "Disconnected. The agents can’t reach #{subscription.service} until it’s connected again.", status: :see_other
  end

  private
    def send_others_to_their_own
      return if Current.admin?
      redirect_to workspace_credentials_path(Current.user.owned_workspaces.find_by(id: Current.workspace&.id) || Current.user.personal_workspace)
    end
end
