# A background helper's own thread (show) and Cancel (destroy), from the
# sidebar under its assistant, its line in the parent thread, or the Helpers panel.
class Conversations::HelpersController < ApplicationController
  include RedrawnByBroadcast

  def show
    @conversation = find_in_workspace(:conversations, params[:conversation_id])
    @agent = @conversation.agent
    raise ActiveRecord::RecordNotFound if @agent.workspace.self_serve?
    @helper = @conversation.helpers.find(params[:id])
    @groups = Workspace::Group.of(Current.user)
  end

  def destroy
    conversation = find_in_workspace(:conversations, params[:conversation_id])
    helper = conversation.helpers.find(params[:id])
    redrawn_by_broadcast helper.cancel, refusal: "That helper had already finished.", fallback: conversation
  end
end
