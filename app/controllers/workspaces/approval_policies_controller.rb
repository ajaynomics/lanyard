# Which calls of a workspace's agents ask a person first (#226,
# Workspace::ApprovalPolicy): its owner's choice alone, a personal workspace's
# too. Blank goes back to the install's default. Anyone else finds no such
# workspace.
class Workspaces::ApprovalPoliciesController < ApplicationController
  def update
    @workspace = Current.user.owned_workspaces.find(params[:workspace_id])
    attributes = params.expect(workspace: [ :approval_policy ])
    if Workspace::ApprovalChange.save_workspace_policy(@workspace, attributes, by: Current.user, email: Current.email)
      ahoy.track "Workspace approval policy chosen", workspace_id: @workspace.id if @workspace.saved_change_to_approval_policy?
      redirect_to @workspace, status: :see_other, notice: notice
    else
      render "workspaces/show", status: :unprocessable_entity
    end
  end

  private
    # A self-serve owner's names her choice as her page's option does, in the approved words.
    def notice
      policy = @workspace.approvals
      if @workspace.self_serve?
        "Saved. Before she acts: #{policy.others? ? "Ask before anything that reaches other people" : policy}."
      else
        "#{@workspace}: #{policy.to_s.downcase_first}."
      end
    end
end
