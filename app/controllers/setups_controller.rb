# After signing up, one step to a page (15 Dec 2026: "more web app style set up steps"). Which steps there are,
# and which is done, comes from her records: her cell (while it isn't confirmed, a wait for her number then the box for
# the code it texts, ApprovalPhone#text_held_code), then her first agent's card and a check of her phone and email for
# its hello (Agent::Welcome), then, where her welcome email offers it (Agent::GmailConnect), Gmail, which she can skip.
# Then home. Without a first agent she can still reach, home.
class SetupsController < ApplicationController
  def show
    @agent = Current.user.agents.find_by(id: Current.user.starter)
    return redirect_to root_path, status: :see_other unless @agent&.conversation

    @phone = Current.user.approval_phone
    @connect = Agent::GmailConnect.link(@agent)
    @steps = [ ("Confirm your cell" if @phone), "Meet #{@agent.name}", ("Connect Gmail (optional)" if @connect) ].compact
    if @phone && !@phone.confirmed?
      @step = 0
      @phone.text_held_code(@phone.agent)
      # Said on the page, not as toasts.
      @code_error, @code_sent = flash[:code_error], flash[:code_sent]
      flash.delete(:code_error).delete(:code_sent)
      return render(:waiting) unless @phone.agent.phone_number
      return render(:code, locals: { home:, skippable: !Delivery.for(@agent.workspace, @agent).headless? })
    end

    @step = @phone ? 1 : 0
    if @connect && params[:step] == "connect"
      @step += 1
      return render(:connect, locals: { home: })
    end

    waiting = Current.user.needs_you.count { it.conversation.agent_id == @agent.id }
    @card = Agent::Card.new(@agent.conversation, waiting: waiting, week: Agent::Week.new(Current.user).items_for(@agent))
    render locals: { home: }
  end

  private
    # Her agent's card on home, where every step ends.
    def home = root_path(anchor: helpers.dom_id(@agent, :home))
end
