# A tool call's card in its thread (invocations/_invocation), which an open
# page fetches when a broadcast says it changed (Invocation#show), rendered for
# the signed-in person looking at the page.
class Conversations::InvocationsController < ApplicationController
  include Refetched

  before_action do
    @conversation = find_in_workspace(:conversations, params[:conversation_id])
    @invocation = @conversation.invocations.find(params[:id])
  end

  def show
    return head :not_acceptable unless request.format.turbo_stream?
    response.set_header("Cache-Control", "no-store")
  end
end
