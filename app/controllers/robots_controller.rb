# The install's robots.txt: crawlers may fetch every page, to read its noindex. What it says of
# search follows APP__INDEXABLE_SITE, as the pages' own headers do (config/application.rb).
class RobotsController < ApplicationController
  allow_unauthenticated_access

  def show
    @indexable = DurableAssistants.config(:app, :indexable_site)
  end
end
