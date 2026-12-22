# A person allows one exact tool call, or allows it always (Permission), or
# denies it. What "Always" covers comes from the call, never from the form.
#
# The Watch asks for JSON with its own token, and answers the card it showed
# (Invocation::Card): it names the card's version, and allows only a small
# card, once.
class Conversations::Invocations::ApprovalsController < ApplicationController
  include InvocationScoped
  allow_watch_access only: :create

  before_action :require_setup_owner_session, if: -> { @invocation.tool_enable? }
  before_action :answer_shown_card, if: -> { request.format.json? }
  rescue_from Invocation::NotTheApprover, with: :not_the_approver
  rescue_from Invocation::StaleApproval, with: :stale_approval
  rescue_from Invocation::ConsentRequired, with: :consent_required

  def show
    response.set_header("Cache-Control", "no-store")
    render partial: "invocations/saved_sign_in_choice", locals: { invocation: @invocation, from: nil }
  end

  def create
    case params.expect(:decision)
    when "approve"
      # A sign-in is approved only by saving it (SignInsController), and a
      # question only by its answer: Invocation#approve! checks.
      always = params[:always].presence
      if always == Invocation::SavedSignIn::CHOICE
        raise Invocation::NotTheApprover if watch_request?
        @invocation.saved_sign_in.grant!(by: Current.user, verified_email: Current.session&.email)
      else
        raise ActionController::BadRequest if always && !@invocation.always_choices.include?(always)
        @invocation.approve!(by: Current.user, always: always, version: params[:version],
          verbal_consent: params[:verbal_consent] == "1")
      end
    when "deny"
      # The sign-in card's Decline comes here too.
      raise Invocation::Conflict unless @invocation.asks.in?(%i[ approval sign_in ])
      @invocation.deny!(by: Current.user)
    else raise ActionController::BadRequest
    end
    ahoy.track "Approval answered", agent_id: @conversation.agent_id, tool: @invocation.call_name, decision: params[:decision], always: always
    if request.format.json?
      render json: answered(Invocation::Card.new(@invocation.reload, person: Current.user))
    elsif params[:from] == "approvals"
      answered_from_needs_you
    else
      redirect_to conversation_page_path(@conversation), status: :see_other
    end
  end

  private
    # The phone answers a notice's button in the background, where no page
    # loads to set its icon's badge: the answer says how many cards still wait.
    def answered(card) = card.as_json.merge(waiting: Current.user.needs_you_count)

    # A shared install sign-in may use the owner's account, but cannot make
    # this settings decision for the owner. A Watch carries no verified email.
    def require_setup_owner_session
      email = Current.session&.email.presence
      raise Invocation::NotTheApprover unless !watch_request? && email && email.casecmp?(Current.user.email.to_s)
    end

    def stale_approval
      if request.format.json?
        render json: Invocation::Card.new(@invocation.reload, person: Current.user).as_json.merge(error: "changed"), status: :conflict
      else
        message = @invocation.instruction_change? ? @invocation.error : "This preview changed. Review it before allowing it."
        destination = params[:from] == "approvals" ? approval_path(@invocation) : conversation_page_path(@conversation)
        redirect_to destination, alert: message, status: :see_other
      end
    end

    def consent_required(error)
      return render json: Invocation::Card.new(@invocation.reload, person: Current.user).as_json.merge(error: "consent_required", message: error.message), status: :unprocessable_entity if request.format.json?

      redirect_to (params[:from] == "approvals" ? approval_path(@invocation) : conversation_page_path(@conversation)), alert: error.message, status: :see_other
    end

    # A call only one person may allow (Tool#approver), answered by another
    # member: refused, and back to the card, which still waits for them.
    def not_the_approver
      if request.format.json?
        render json: Invocation::Card.new(@invocation.reload, person: Current.user).as_json.merge(error: "not_the_approver"), status: :forbidden
      else
        alert = if params[:always] == Invocation::SavedSignIn::CHOICE
          "Only the current workspace owner, signed in with their own verified email, can grant this."
        else
          "Only #{@invocation.approver} can allow this."
        end
        redirect_back_or_to conversation_page_path(@conversation), alert:, status: :see_other
      end
    end

    # From the card alone (approvals/show): the phone app closes its sheet and
    # refreshes Needs you beneath, which says what was done as a toast; a
    # browser goes back to the list. The flash outlives the app's refresh
    # signal, which reads none, for the list it refreshes.
    def answered_from_needs_you
      flash[:notice] = params[:decision] == "approve" ? "Allowed." : "Denied."
      refresh_or_redirect_to approvals_path, status: :see_other
    end

    # The same answer again is the answer already given, so a reply lost on
    # the way and asked again decides nothing twice. A card that changed since
    # it was shown, or is too long for the small screen, is not allowed from it.
    # Declining is always safe, so it is applied whatever card was shown.
    def answer_shown_card
      card = Invocation::Card.new(@invocation, person: Current.user)
      raise ActionController::BadRequest if params[:always].present?
      if card.decided?(params[:decision], by: Current.user)
        render json: answered(card)
      elsif !@invocation.answerable?
        raise Invocation::Conflict
      elsif params[:decision] != "deny" && !card.current?(params[:version])
        render json: card.as_json.merge(error: "changed"), status: :conflict
      elsif params[:decision] == "approve" && !card.small?
        render json: card.as_json.merge(error: "phone_only"), status: :conflict
      end
    end
end
