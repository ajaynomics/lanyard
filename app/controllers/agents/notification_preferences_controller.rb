module Agents
  class NotificationPreferencesController < ApplicationController
    def update
      raise ActiveRecord::RecordNotFound unless personal_sign_in?

      workspace_id, agent_id = request.path_parameters.values_at(:workspace_id, :agent_id)
      membership = Current.user.memberships.find_by!(workspace_id: workspace_id)
      agent = membership.with_lock do
        raise ActiveRecord::RecordNotFound unless membership.workspace_id.to_s == workspace_id && membership.user_id == Current.user.id

        agent = membership.workspace.agents.find(agent_id)
        raise ActiveRecord::RecordNotFound unless agent.to_param == agent_id

        enabled = Agent::NotificationPreference::CHOICES.fetch(params[:choice]) { raise ActionController::BadRequest }
        membership.set_notification_preference!(agent, enabled)
        agent
      end
      saved agent
    end
  end
end
