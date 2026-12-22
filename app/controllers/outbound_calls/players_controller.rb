# A call's player, which its card loads per viewer (outbound_calls/_audio): a broadcast can't hold the owner's.
# Anyone else, or no call, gets the same empty frame.
class OutboundCalls::PlayersController < ApplicationController
  include OwnedOutboundCall

  def show
    @call = owned_call
    @frame = ActionView::RecordIdentifier.dom_id(OutboundCall.new(id: params[:outbound_call_id].to_i), :player)
    response.headers["Cache-Control"] = "private, no-store"
    render layout: false
  end
end
