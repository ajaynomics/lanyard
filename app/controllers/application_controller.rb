class ApplicationController < ActionController::Base
  include Authentication, SelfServeHidden

  # Only allow modern browsers supporting webp images, web push, badges, import maps, CSS nesting, and CSS :has.
  allow_browser versions: :modern

  # Changes to the importmap will invalidate the etag for HTML responses
  stale_when_importmap_changes

  rescue_from DurableAssistants::PiDurable::Client::Error, with: :agent_unavailable

  before_action { Current.place = PhoneNumberOrder::Place.from_headers(request.headers) }
  before_action :hold_for_the_sign_up_card

  private
    # The sign-up card (SignUp) holds the terms, the emergency notice and the cell check, so until it is signed a
    # page of the app sends the person back to it, however they reached the page, and anything else asked of the app
    # is refused. The username form, unlike it, is offered once, on the way in (Authentication#start_session_for).
    # The phone app is held too: it has no sign-up of its own, and its User-Agent is only a claim any browser can make.
    def hold_for_the_sign_up_card
      return unless Current.user && SignUp.for?(Current.user)

      # A Turbo Stream's type reads as HTML too (format.html?), so only a page is sent to the card.
      request.format.to_sym == :html ? redirect_to(edit_sign_up_path, status: :see_other) : head(:forbidden)
    end

    # A small setting saved as it changed: back to the page it was changed on,
    # which morphs in place and says "Saved" (layouts/settings).
    def saved(fallback)
      flash[:saved] = true
      redirect_back_or_to fallback, status: :see_other
    end

    def unreachable_words = Conversation::UNREACHABLE_WORDS

    # The agent a refused request was for, whose name a self-serve refusal says (Conversation::Failure.refusal); a
    # page that knows it says so.
    def refused_agent = nil

    def agent_unavailable(error)
      Rails.error.report(RuntimeError.new("Sidecar unavailable (#{error.class.name})"), handled: true, context: { status: error.status, category: error.category })
      message = Conversation::Failure.refusal(error.category, Current.workspace, agent: refused_agent) || unreachable_words
      respond_to do |format|
        format.html { redirect_back_or_to root_path, alert: message, status: :see_other }
        format.turbo_stream { render turbo_stream: turbo_stream.update("flash", partial: "layouts/flash", locals: { messages: { alert: message } }), status: error.status }
        format.json { render json: { error: error.category || "agent_unavailable", message: message }, status: error.status }
        format.any { head error.status }
      end
    end
end
