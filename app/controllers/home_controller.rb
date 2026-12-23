# Home, after sign-in and after sign-up: the person's assistants, a card each
# (home/_card): how to text and email her, and what she is connected to. Her
# threads are a link away, on their own page (ConversationsController).
class HomeController < ApplicationController
  def show
    @agents = Current.user.agents.includes(:user, :conversation, workspace: :mcp_servers).order(:id)
    waits = Current.user.needs_you
    # Counted as the badge counts them (User#needs_you), each on her own card.
    @waiting = waits.map { it.conversation.agent_id }.tally
    # Signed up and her cell not yet confirmed: one step left, the code on /setup, or held until her number lands.
    # Once something waits on them in a self-serve workspace, that comes first and the step makes way.
    @code_phone = Current.user.approval_phone&.then { it if it.needs_code_step? } if waits.none? { it.conversation.agent.workspace.self_serve? }
  end
end
