# The session cookie holds where the person was going and what a sign-in is
# in the middle of (return_to, the workspace last used, the ID token for
# Sign out); who is signed in is a Session record, named by its own signed
# cookie, kept the same way (Authentication#start_session_for). Secure in
# production (over https only), never readable by scripts, and Lax so it comes
# back on the return from the provider, a top-level GET from another site (Strict
# would drop it and the callback would find no session). It lasts 30 days from
# the last visit, as a sign-in does (Session::LASTS). The key names the project.
Rails.application.config.session_store :cookie_store,
  key: "_durable_assistants_session", expire_after: 30.days, secure: Rails.env.production?, httponly: true, same_site: :lax

# Background fetches browsers make alongside navigations, and Hotwire Native's
# empty navigation signals, never own the session or show a flash (WithoutSession).
Rails.application.config.to_prepare do
  [ Rails::PwaController, Rails::HealthController, Turbo::Native::NavigationController ].each { it.include WithoutSession }
end
