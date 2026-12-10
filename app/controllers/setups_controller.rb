# After signing up: while their cell isn't confirmed, a wait for her number
# then the box for the code it texts (ApprovalPhone#text_held_code); then the
# person's first agent's card, a check of their phone and email for its hello
# (Agent::Welcome).
# Without a first agent they can still reach, home.
class SetupsController < ApplicationController
  def show
    @agent = Current.user.agents.find_by(id: Current.user.starter)
    return redirect_to root_path, status: :see_other unless @agent&.conversation

    @phone = Current.user.approval_phone
    if @phone && !@phone.confirmed?
      @phone.text_held_code(@phone.agent)
      # Said on the page, not as toasts.
      @code_error, @code_sent = flash[:code_error], flash[:code_sent]
      flash.delete(:code_error).delete(:code_sent)
      return render(@phone.agent.phone_number ? :code : :waiting)
    end

    waiting = Current.user.needs_you.count { it.conversation.agent_id == @agent.id }
    @card = Agent::Card.new(@agent.conversation, waiting: waiting, week: Agent::Week.new(Current.user).items_for(@agent))
  end
end
