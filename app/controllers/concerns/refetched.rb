# What an open page fetches when a broadcast says a part of it changed (the
# refetch stream action, application.js): that part as it is now, as a Turbo
# Stream alone. A part is large, and the cable database keeps every broadcast
# whether or not a page listens, so the broadcast names the part and where it
# is, and only a page that shows it asks. Never a page of its own: however
# often a tab open on another workspace fetches, the one the person opened
# last, where New agent starts, stays as it was. Each action answers anything
# but a stream with 406, once it has found its record, so another's is not
# found first, as by any other address.
module Refetched
  extend ActiveSupport::Concern

  private
    def opening_a_page? = false
end
