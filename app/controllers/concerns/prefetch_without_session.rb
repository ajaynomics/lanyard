# Turbo (X-Sec-Purpose: prefetch) and browser speculation rules
# (Sec-Purpose: prefetch) fetch links ahead of a click. They never own the
# session or show a flash: skipping the session stops expire_after from
# re-sending a stale cookie over an in-flight redirect's flash, and clearing
# the in-memory flash stops layouts from rendering a pending flash ahead of
# time without spending the cookie's copy.
module PrefetchWithoutSession
  extend ActiveSupport::Concern

  included do
    before_action :skip_session_on_prefetch
  end

  private
    def skip_session_on_prefetch
      return unless prefetch_request?
      request.session_options[:skip] = true
      flash.clear
    end

    def prefetch_request?
      request.get? && (request.headers["X-Sec-Purpose"] == "prefetch" || request.headers["Sec-Purpose"].to_s.include?("prefetch"))
    end
end
