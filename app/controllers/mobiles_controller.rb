# Signing up, after the handle (UsernamesController): the person's mobile, so
# their first agent's number is ordered in its area code and texts its code
# there once it has one (ApprovalPhone.hold). Skipping orders nothing: a
# number waits for a mobile (Agent#ready_for_number?).
class MobilesController < ApplicationController
  rate_limit to: 5, within: 10.minutes, only: :update, by: -> { Current.user.id }

  before_action { @starter = Current.user.starter or redirect_to(onward, status: :see_other) }

  def edit
    @phone = Current.user.approval_phone
    # Confirmed: on, with the notice its code left (Settings::ApprovalPhonesController#update); reading no flash here keeps it.
    return redirect_to onward, status: :see_other if @phone&.confirmed?

    @phone&.text_held_code(@starter)
    # Said on the page, not as toasts, as /setup does (Settings::ApprovalPhonesController).
    @code_error, @code_sent = flash[:code_error], flash[:code_sent]
    flash.delete(:code_error).delete(:code_sent)
  end

  def update
    return skip if params.key?(:skip)

    number = params.expect(approval_phone: [ :number ])[:number]
    if ApprovalPhone.give(Current.user, number, agent: @starter, text_consent: params[:text_consent] == "1")
      redirect_to edit_mobile_path, status: :see_other
    else
      redirect_to edit_mobile_path, alert: ApprovalPhone.refusal(number) || ApprovalPhone::NOT_A_CELL, status: :see_other
    end
  end

  private
    def skip
      redirect_to onward, status: :see_other
    end

    def onward = session.delete(:return_to) || settings_account_path
end
