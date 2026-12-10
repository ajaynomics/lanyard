# Settings, Apple Watch: the Watches with a token of their own (Watch), each
# revoked at /watches/:id, or, with none, how one connects.
class Settings::WatchesController < ApplicationController
  layout "settings"

  def index
    # A self-serve workspace's install has no iPhone app, and only that app gives a Watch its token.
    raise ActiveRecord::RecordNotFound if Current.workspace.self_serve?
    @watches = Current.user.watches.active.order(:created_at)
  end
end
