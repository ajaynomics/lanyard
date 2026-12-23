# After signing up, one setup page (/setup): confirm the cell code if her number is ready (with Skip for now
# going straight into the setup page unless headless), otherwise show the setup page right away without
# looping on "getting her phone number" and without waiting for the computer.
class SetupsController < ApplicationController
  ALL_SET = "You’re all set. Next, connect your tools or start chatting."

  def show
    @agent = Current.user.agents.find_by(id: Current.user.starter)
    return redirect_to root_path, status: :see_other unless @agent&.conversation

    @conversation = @agent.conversation
    @workspace = @agent.workspace
    @phone = Current.user.approval_phone
    @connect = Agent::GmailConnect.link(@agent)
    skippable = !Delivery.for(@workspace, @agent).headless?

    if @phone&.needs_code_step? && @phone.agent.phone_number.present? && !(skippable && params[:skip_code] == "1")
      @phone.text_held_code(@phone.agent)
      @code_error, @code_sent = flash[:code_error], flash[:code_sent]
      flash.delete(:code_error).delete(:code_sent)
      return render(:code, locals: { skip: setup_path(skip_code: 1), skippable: })
    end

    # Said once nothing more is asked of her: not while her code is skipped for now or waits on her number.
    @all_set = @phone.present? && !@phone.needs_code_step?
    @waiting_for_number = @phone.present? && !@phone.confirmed? && @phone.agent.phone_number.nil?
  end
end
