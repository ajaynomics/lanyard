module SessionsHelper
  # The phone app says in its user agent that it signs in through its own
  # browser sheet (NativeSignIn). It only changes which button the sign-in
  # page shows: nothing is let in by it.
  def native_sign_in_app? = request.user_agent.to_s.include?("NativeSignIn/1")

  # Someone can sign in here: a provider is set up, or this is development.
  def sign_in_offered? = DurableAssistants::Oidc.configured? || Rails.env.development?

  # The install serves its Terms and Privacy (APP__LEGAL_PAGES), so the sign-in page links them.
  def legal_pages? = site_pages? && DurableAssistants.config(:app, :legal_pages)

  # The install has its own site (config/routes/site.rb, drawn where it is there): its prices, and Terms and Privacy.
  def site_pages? = _routes.named_routes.key?(:pricing)
end
