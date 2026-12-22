# The phone app's sign-out at the OIDC provider. The provider's session is
# the app's browser sheet's, in Safari's cookies, out of its web view's reach,
# so once the app has signed out here (SessionsController#destroy) it opens
# `new` in that sheet (NativeSignIn.signOut). That goes on to the provider's
# logout, which ends the provider's session and comes back to `show`, which
# hands the sheet back to the app.
class NativeSignOutsController < ApplicationController
  allow_unauthenticated_access
  # Open to the internet, as the sign-in sheet's page is. The provider signs
  # anyone out who is sent to its logout; this sends no one anywhere else.
  rate_limit to: 10, within: 3.minutes, name: "native-sign-out"

  before_action { response.set_header("Referrer-Policy", "no-referrer") }

  def new
    redirect_to DurableAssistants::Oidc.sign_out_url(returning_to: native_sign_out_url) || back_to_the_app, allow_other_host: true
  end

  def show
    redirect_to back_to_the_app, allow_other_host: true
  end

  private
    def back_to_the_app = "#{NativeSignIn.scheme}://signed-out"
end
