# For the install's admins: every workspace's agents, newest first, the last
# week's mail that named none (AgentsMailbox), by date, to and from only, and
# one's page, where the admin says why before its thread shows
# (Admin::Agents::ViewsController). To anyone else none of it exists.
class Admin::AgentsController < ApplicationController
  layout "settings"

  SHOWN_MESSAGES = 100

  before_action { raise ActionController::RoutingError, "Not Found" unless Current.admin? }

  def index
    @agents = Agent.includes(:workspace, :user, :conversation).order(created_at: :desc, id: :desc).limit(500) # tenancy-ok: the install's admins look across every workspace
    @unrouted = ActionMailbox::InboundEmail.bounced.where(created_at: 7.days.ago..).order(id: :desc).limit(50)
  end

  def show
    @viewed = Agent.find(params[:id]) # tenancy-ok: the install's admins look across every workspace; the thread shows only once opened
  end
end
