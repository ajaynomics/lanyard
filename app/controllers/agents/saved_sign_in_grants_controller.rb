class Agents::SavedSignInGrantsController < ApplicationController
  include AgentSettings
  # Not found for a self-serve owner (SettingsHelper#agent_sections).
  before_action { raise ActiveRecord::RecordNotFound if @agent.workspace.self_serve? }

  def destroy
    @agent.with_lock do
      grant = @agent.saved_sign_in_grants.where(workspace_id: @agent.workspace_id).find(params[:id])
      return head :forbidden unless SavedSignInGrant.owner_session?(@agent, Current.user, Current.session&.email)

      grant.destroy!
    end
    redirect_to agent_section_path(@agent, :permissions), notice: "Removed. #{@agent} will ask before filling this saved sign-in.", status: :see_other
  end
end
