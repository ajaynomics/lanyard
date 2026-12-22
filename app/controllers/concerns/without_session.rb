# Background fetches (icons, the service worker, the manifest, health checks,
# path configurations) never own the session or show a flash. Clearing etaggers
# stops Rails from spending the flash on ETag checks, and skipping the session
# stops expire_after from re-sending a stale session cookie over an in-flight
# redirect's flash.
module WithoutSession
  extend ActiveSupport::Concern

  included do
    self.etaggers = []
    before_action { request.session_options[:skip] = true }
  end
end
