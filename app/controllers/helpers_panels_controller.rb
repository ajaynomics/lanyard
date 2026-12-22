# A workspace's Helpers panel alone (helpers/_panel), the workspace its address
# names (WorkspaceScoped), which its page (HelpersController) fetches when a
# broadcast says it changed (ListedInHelpersPanel).
class HelpersPanelsController < ApplicationController
  include WorkspaceScoped, Refetched
  # Not a self-serve owner's: she has no Helpers.
  hidden_in_self_serve -> { Current.workspace }

  def show
    return head :not_acceptable unless request.format.turbo_stream?
    @helpers = Current.workspace.helpers.own
    @runs = Current.workspace.workflow_runs
  end
end
