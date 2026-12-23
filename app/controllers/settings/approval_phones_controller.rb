# The person's mobile for approvals by text (ApprovalPhone): asking for a
# code, typing it back, and forgetting the number. Offered only where one of
# their agents texts from its own number, which texts the code.
class Settings::ApprovalPhonesController < ApplicationController
  rate_limit to: 5, within: 10.minutes, only: :create, by: -> { Current.user.id }

  before_action :require_texting_agent, only: :create

  def create
    number = params.expect(approval_phone: [ :number ])[:number]
    if ApprovalPhone.ask(Current.user, number, agent: @agent, text_consent: params[:text_consent] == "1")
      return redirect_to(code_screen || settings_account_path(anchor: "approval_phone"), alert: "We couldn’t text your code.", status: :see_other) unless @agent.texts_out?
      return redirect_to(code_screen, flash: { code_sent: true }, status: :see_other) if code_screen

      redirect_to settings_account_path(anchor: "approval_phone"), status: :see_other
    else
      redirect_to settings_account_path(anchor: "approval_phone"), alert: ApprovalPhone.refusal(number) || ApprovalPhone::NOT_A_CELL, status: :see_other
    end
  end

  def update
    phone = Current.user.approval_phone or raise ActiveRecord::RecordNotFound
    if code_screen
      # Signing up, the code box on /setup (SetupsController) or the mobile's (MobilesController): back there, saying why a code was refused.
      # The mobile's goes on once the cell is confirmed (MobilesController#edit), so it takes this page's notice with it.
      confirmed = phone.confirm(params.expect(approval_phone: [ :code ])[:code])
      error = refusal(phone) unless confirmed
      redirect_to code_screen, flash: { code_error: error, notice: (confirmed_notice(phone) if confirmed && params[:mobile]) }.compact, status: :see_other
    elsif phone.confirm(params.expect(approval_phone: [ :code ])[:code])
      redirect_to settings_account_path(anchor: "approval_phone"), notice: confirmed_notice(phone), status: :see_other
    else
      redirect_to settings_account_path(anchor: "approval_phone"), alert: "That code doesn’t match, or it’s expired.", status: :see_other
    end
  end

  def destroy
    Current.user.approval_phone&.destroy!
    redirect_to settings_account_path, status: :see_other
  end

  private
    def confirmed_notice(phone)
      phone.textable? ? "Got it. I’ll text #{phone.label} when I need your yes." : "Got it. #{phone.label} is confirmed. Text me from it any time."
    end

    # The sign-up screen with the code box that asked, if one did: /setup, or the handle path's mobile screen.
    def code_screen
      if params[:setup] then "/setup"
      elsif params[:mobile] then edit_mobile_path
      end
    end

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
