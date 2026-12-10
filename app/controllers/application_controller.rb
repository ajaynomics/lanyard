class ApplicationController < ActionController::Base
  include Authentication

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
    # The phone app signs up its own way.
    def hold_for_the_sign_up_card
      return unless Current.user && !hotwire_native_app? && SignUp.for?(Current.user)

      # A Turbo Stream's type reads as HTML too (format.html?), so only a page is sent to the card.
      request.format.to_sym == :html ? redirect_to(edit_sign_up_path, status: :see_other) : head(:forbidden)
    end

    # A small setting saved as it changed: back to the page it was changed on,
    # which morphs in place and says "Saved" (layouts/settings).
    def saved(fallback)
      flash[:saved] = true
      redirect_back_or_to fallback, status: :see_other
    end

    def agent_unavailable(error)
      message = Conversation::Failure.refusal(error.category, Current.workspace) || "The agent is not reachable right now. Try again shortly."
      respond_to do |format|
        format.html { redirect_back_or_to root_path, alert: message }
        format.turbo_stream { render turbo_stream: turbo_stream.update("flash", partial: "layouts/flash", locals: { messages: { alert: message } }), status: error.status }
        format.json { render json: { error: error.category || "agent_unavailable", message: message }, status: error.status }
        format.any { head error.status }
      end
    end
end
