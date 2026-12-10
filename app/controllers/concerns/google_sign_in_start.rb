# Hands this browser to Google's sign-in for one issued start (GoogleAccountStart): a nonce of its own in a cookie,
# which the callback asks for, then a 303 to Google. Shared by the start page's form (GoogleAccountStartsController)
# and her connect link's button (ConnectGoogleLinksController), so the two can't drift apart.
module GoogleSignInStart
  extend ActiveSupport::Concern

  private
    # A 303 to Google, or nil when the start is unknown, used, lapsed or no longer allowed.
    def start_google_sign_in(start_token)
      browser = cookies[browser_cookie]
      browser = SecureRandom.urlsafe_base64(32) unless GoogleAccountStart.browser_nonce?(browser)
      url = GoogleAccountStart.start(start_token, browser: browser) or return

      cookies[browser_cookie] = { value: browser, httponly: true, secure: request.ssl?, same_site: :lax,
        path: "/", expires: GoogleAccountStart::LASTS.from_now }
      # The provider URL includes state. Don't emit Rails' redirect log for it.
      head :see_other, location: url
    end

    def browser_cookie = request.ssl? ? "__Host-google_account_start" : "google_account_start"
end
