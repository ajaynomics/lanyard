# An install admin opens an agent's thread, read-only, saying why in the form's
# body so the reason stays out of addresses and logs. Each opening is one row
# (Agent::AdminView); its page shows the thread to that admin, for that agent,
# while it is open (OPEN_FOR), refreshed as messages arrive, and seeing it again
# then records nothing more. After that, the admin says why again. To anyone
# else none of it exists.
class Admin::Agents::ViewsController < ApplicationController
  layout "settings"

  before_action { raise ActionController::RoutingError, "Not Found" unless Current.admin? }
  before_action { @viewed = Agent.find(params[:agent_id]) } # tenancy-ok: the install's admins look across every workspace, each opening recorded

  def create
    view = Agent::AdminView.new(agent: @viewed, user: Current.user, email: Current.email, reason: params.dig(:admin_view, :reason))
    return render("admin/agents/show", status: :unprocessable_content) unless view.save

    redirect_to admin_agent_view_path(@viewed, view)
  end

  def show
    opening = Agent::AdminView.lasting.where(agent: @viewed, user: Current.user).find_by(id: params[:id]) # tenancy-ok: reached through the agent above
    return redirect_to admin_agent_path(@viewed) unless opening

    @conversation = @viewed.conversation
    @messages = @conversation ? @conversation.messages.shown.reverse_order.limit(Admin::AgentsController::SHOWN_MESSAGES).to_a.reverse : []
    @views = Agent::AdminView.where(agent: @viewed).order(id: :desc).limit(20) # tenancy-ok: reached through the agent above
    render "admin/agents/show"
  end
end
