# An admin's Let in on the waitlist: the email may sign in from now
# (Admission.let_in?), and is told so once (WaitlistMailer#admitted). To anyone
# else it doesn't exist.
class Admin::WaitlistEntries::AdmissionsController < ApplicationController
  before_action { raise ActionController::RoutingError, "Not Found" unless Current.admin? }

  def create
    entry = WaitlistEntry.find(params[:waitlist_entry_id]) # tenancy-ok: the install's one list, for its admins
    entry.admit!
    redirect_to admin_waitlist_path, status: :see_other, notice: "Let in #{entry.email}."
  end
end
