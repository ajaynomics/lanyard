# A helper or a workflow's run, listed in the Helpers panels (helpers/_panel):
# when it changes, its agent's panel and its workspace's are told to fetch the
# panel afresh, and morph it in place. A stream, not a page refresh: Turbo
# drops a refresh that arrives while the page is still fetching the one
# before, so a report or a step moments after another could leave the panel
# behind. The stream names where to fetch, not the panel itself, which the
# cable database would keep whether or not a page shows it. A page fetches one
# at a time, and any signal that arrives meanwhile asks for one more after it
# (the refetch stream action, application.js), so the last panel it shows was
# drawn after the last signal, with everything saved before it.
module ListedInHelpersPanel
  extend ActiveSupport::Concern

  private
    def redraw_helpers_panels
      agent, workspace = conversation.agent, conversation.workspace
      routes = Rails.application.routes.url_helpers
      redraw_helpers_panel agent, from: routes.agent_helpers_panel_path(agent)
      redraw_helpers_panel workspace, from: routes.workspace_helpers_panel_path(workspace)
    end

    def redraw_helpers_panel(owner, from:)
      Turbo::StreamsChannel.broadcast_action_to owner, :helpers, action: :refetch, target: "helpers_panel", attributes: { src: from }
    end
end
