# A link to connect her Gmail, Calendar or Drive, opened with no sign-in to the app (Agent::GmailConnect). Its GET
# only shows one button and issues nothing, so an email preview or a second tab can't replace a sign-in already in
# progress. The button's POST issues a fresh one-use start (GoogleAccountStart) and hands this browser to Google
# (GoogleSignInStart). A lapsed or used link says only whom to text for a new one and issues no start; one not
# signed here names no one.
class ConnectGoogleLinksController < ApplicationController
  include GoogleSignInStart

  allow_unauthenticated_access
  skip_before_action :track_ahoy_visit
  layout "outside"

  before_action :protect_page
  before_action :set_connect
  rate_limit to: 30, within: 1.minute, name: "show", only: :show
  rate_limit to: 10, within: 1.minute, name: "start", only: :create

  # As at the Google start: the page's no-referrer form sends Origin null, which Rails' origin check refuses, so
  # the POST requires the browser's same-origin Fetch Metadata instead, narrower than Rails' own (same-site too).
  self.forgery_protection_origin_check = false

  def show
    render :expired, status: :gone unless @connect.live?
  end

  def create
    return head :forbidden unless request.headers["Sec-Fetch-Site"] == "same-origin"

    token = @connect.start_token
    # Started from her link, it is turned on once signed in, and she is told (GoogleAccountStartsController#callback).
    session[:google_link_start] = @connect.connector.id if token
    (token && start_google_sign_in(token)) || render(:expired, status: :gone)
  rescue GoogleAccountStart::Unavailable => unavailable
    # Not "expired": the link is fine, and works once the app can be read again.
    render plain: unavailable.message, status: :service_unavailable
  end

  private
    def protect_page
      no_store
      response.set_header("Referrer-Policy", "no-referrer")
      # The browser cookie the callback asks for is set on the app's own origin alone.
      head :not_found unless request.base_url == GoogleAccountStart.canonical_origin
    end

    def set_connect
      @connect = Agent::GmailConnect.from_token(params[:token])
      render :expired, status: :not_found unless @connect
    end
end
