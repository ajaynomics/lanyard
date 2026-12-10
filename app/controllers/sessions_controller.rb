# The sign-in provider authenticates; this controller turns a verified identity into a
# session, for the addresses the app admits. If the provider cannot be reached, nobody
# is let in.
class SessionsController < ApplicationController
  allow_unauthenticated_access only: %i[ new create failure ]
  # Signing out ends it whether or not the sign-up card is signed.
  skip_before_action :hold_for_the_sign_up_card, only: :destroy
  # Open to the internet: each answer is a page. The callback's own limit is
  # ahead of OmniAuth (DurableAssistants::SignInLimit), which answers some itself.
  rate_limit to: 30, within: 1.minute, only: %i[ new failure ], name: "pages"

  UNCONFIRMED = "Confirm your email first. We sent you a link.".freeze
  NOT_ADMITTED = "That account is not set up here.".freeze

  before_action only: %i[ create failure ] do
    response.set_header("Referrer-Policy", "no-referrer")
  end

  def new
    # Signing in from this page is for this browser, even if the phone app's
    # sign-in was begun here and left (NativeSignIn).
    session.delete(:native_sign_in)
    redirect_to root_path if Session.from(request)
  end

  def create
    auth = request.env["omniauth.auth"]
    claims = auth&.dig("extra", "raw_info") || {}
    email = (claims["email"].presence || auth&.dig("info", "email")).to_s.downcase
    # The strategy has verified the token, issuer included, before we get here.
    # An unconfirmed email could be anyone's, so it signs nobody in.
    unless auth&.uid.present? && claims["email_verified"] == true && Admission.admits?(email)
      end_session
      return redirect_to sign_in_path, alert: (claims["email_verified"] == true ? NOT_ADMITTED : UNCONFIRMED) # turbo-ok: GET callback
    end

    user = User.sign_in!(sub: auth.uid, email: email, name: claims["name"].presence || auth.dig("info", "name"))
    complete_sign_in user, email: email, workspace: user.accept_invitations, id_token: auth.credentials&.id_token
  end

  # Signing out here ends the person's session at the provider too, so the next sign-in asks who they are (OIDC
  # RP-Initiated Logout): the provider signs them out and sends the browser back to this app's front page.
  def destroy
    forget_the_phone if params[:phone] == "forget"
    id_token = session[:id_token]
    end_session
    respond_to do |format|
      format.html do
        if (ajent = ajent_sign_out_url(id_token))
          redirect_to ajent, allow_other_host: true, status: :see_other
        else
          # The app's Settings page tells the app itself (native/session_controller), which starts its tabs afresh.
          resume_or_redirect_to sign_in_path, status: :see_other
        end
      end
      format.json { head :no_content }
    end
  end

  # OmniAuth lands here for every failure. config/initializers/omniauth.rb marks
  # the ones where the provider could not be reached or answered with a server error:
  # a different thing to tell someone from a refusal.
  def failure
    end_session
    return render :unreachable, status: :service_unavailable if params[:message] == "unreachable"
    redirect_to sign_in_path, alert: "Sign-in did not complete." # turbo-ok: GET from OmniAuth
  end

  private
    # The provider's end_session_endpoint, from its discovery document, for the ID token this session signed in with.
    # Without either, or when the provider cannot be reached, only the session here ends.
    def ajent_sign_out_url(id_token)
      return unless id_token && DurableAssistants::Oidc.configured?
      endpoint = OpenIDConnect::Discovery::Provider::Config.discover!(Rails.application.config.x.oidc.issuer).end_session_endpoint
      return if endpoint.blank?
      URI(endpoint).tap do |url|
        url.query = [ url.query.presence, { id_token_hint: id_token, post_logout_redirect_uri: root_url }.to_query ].compact.join("&")
      end.to_s
    rescue *DurableAssistants::Oidc::UNREACHABLE, URI::InvalidURIError
      nil
    end

    # The phone app's Sign out, on its Settings page or from a build reading
    # ios_v2, whose own screen sends JSON, takes its Watch's token and its
    # notifications with the session: the Watch, refused, forgets its token,
    # and this phone is notified no more. The page knows the phone by the
    # session that posted its token (Push::Device.this_session); an older
    # build names its token.
    def forget_the_phone
      Current.user.watches.active.find_each(&:revoke!)
      Current.user.push_devices.this_session(session)&.destroy
      Current.user.push_devices.where(token: params[:device_token].to_s).destroy_all if params[:device_token].present?
    end
end
