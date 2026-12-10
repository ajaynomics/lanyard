# A workflow's run, reached through its thread. Its line in the thread, as it
# stands now, which the thread fetches when a broadcast says it moved
# (Workflow::Run#show); and a person's Cancel (Workflow::Run#cancel): its
# helpers stop and the steps not started never will. The run is redrawn by
# broadcast, on its line in the thread and in the Helpers panel; one that
# already ended says so.
class Conversations::WorkflowRunsController < ApplicationController
  include RedrawnByBroadcast, Refetched

  before_action do
    @conversation = find_in_workspace(:conversations, params[:conversation_id])
    @run = @conversation.workflow_runs.find(params[:id])
  end

  def show
    head :not_acceptable unless request.format.turbo_stream?
  end

  def destroy
    redrawn_by_broadcast @run.cancel, refusal: "That workflow had already finished.", fallback: @conversation
  end
end
