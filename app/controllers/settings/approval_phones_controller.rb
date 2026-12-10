# The person's mobile for approvals by text (ApprovalPhone): asking for a
# code, typing it back, and forgetting the number. Offered only where one of
# their agents texts from its own number, which texts the code.
class Settings::ApprovalPhonesController < ApplicationController
  rate_limit to: 5, within: 10.minutes, only: :create, by: -> { Current.user.id }

  before_action :require_texting_agent, only: :create

  def create
    if ApprovalPhone.ask(Current.user, params.expect(approval_phone: [ :number ])[:number], agent: @agent)
      return redirect_to("/setup", flash: { code_sent: true }, status: :see_other) if params[:setup]

      redirect_to settings_account_path(anchor: "approval_phone"), status: :see_other
    else
      redirect_to settings_account_path(anchor: "approval_phone"), alert: "Use a 10-digit Canadian or US mobile number.", status: :see_other
    end
  end

  def update
    phone = Current.user.approval_phone or raise ActiveRecord::RecordNotFound
    if params[:setup]
      # Signing up, the code box on /setup (SetupsController): back there, saying why a code was refused.
      error = refusal(phone) unless phone.confirm(params.expect(approval_phone: [ :code ])[:code])
      redirect_to "/setup", flash: { code_error: error }.compact, status: :see_other
    elsif phone.confirm(params.expect(approval_phone: [ :code ])[:code])
      redirect_to settings_account_path(anchor: "approval_phone"), notice: "Got it. I’ll text #{phone.label} when I need your yes.", status: :see_other
    else
      redirect_to settings_account_path(anchor: "approval_phone"), alert: "That code doesn’t match, or it’s expired.", status: :see_other
    end
  end

  def destroy
    Current.user.approval_phone&.destroy!
    redirect_to settings_account_path, status: :see_other
  end

  private
    def refusal(phone)
      if phone.attempts >= ApprovalPhone::TRIES
        "Too many tries. Wait a few minutes, then send a new code."
      elsif phone.code.blank? || phone.code_sent_at < ApprovalPhone::CODE_LASTS.ago
        "That code has expired. Send a new one."
      else
        "That code doesn’t match. Check the text and try again."
      end
    end

    def require_texting_agent
      @agent = Current.user.texting_agent or head(:not_found)
    end
end
