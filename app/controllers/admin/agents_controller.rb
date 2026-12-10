# For the install's admins: every workspace's agents, newest first, the last
# week's mail that named none (AgentsMailbox), by date, to and from only, and
# one's thread and status, read-only. The thread shows only once the admin
# says why, and each opening is recorded (Agent::AdminView). To anyone else
# none of it exists.
class Admin::AgentsController < ApplicationController
  layout "settings"

  SHOWN_MESSAGES = 100

  before_action { raise ActionController::RoutingError, "Not Found" unless Current.admin? }

  def index
    @agents = Agent.includes(:workspace, :user, :conversation).order(created_at: :desc, id: :desc).limit(500) # tenancy-ok: the install's admins look across every workspace
    @unrouted = ActionMailbox::InboundEmail.bounced.where(created_at: 7.days.ago..).order(id: :desc).limit(50)
  end

  def show
    @viewed = Agent.find(params[:id]) # tenancy-ok: the install's admins look across every workspace, each opening recorded
    if params[:reason].present?
      Agent::AdminView.create!(agent: @viewed, user: Current.user, email: Current.email, reason: params[:reason])
      @conversation = @viewed.conversation
      @messages = @conversation ? @conversation.messages.shown.reverse_order.limit(SHOWN_MESSAGES).to_a.reverse : []
      @views = Agent::AdminView.where(agent: @viewed).order(id: :desc).limit(20) # tenancy-ok: reached through the agent above
    end
  end
end
