# For the install's admins: the waitlist (WaitlistEntry), newest first. To
# anyone else it doesn't exist.
class Admin::WaitlistsController < ApplicationController
  layout "settings"

  SHOWN = 500

  before_action { raise ActionController::RoutingError, "Not Found" unless Current.admin? }

  def show
    @entries = WaitlistEntry.order(created_at: :desc, id: :desc).limit(SHOWN) # tenancy-ok: the install's one list, for its admins
  end
end
