# Watch and type on a conversation's screen through noVNC and the private
# sidecar relay. Only a conversation's ordinary Sprite can be shared by link;
# a boxd machine's screen is its owner's alone (Conversation#own_screen_for?).
class Conversations::ScreensController < ApplicationController
  include ScreenRelay

  def show
    @conversation = find_in_workspace(:conversations, params[:conversation_id])
    person = Current.user
    ssh_screen = @conversation.ssh_screen_for(person)
    retained = @conversation.retained_browser_for?(person)
    @private_screen = retained || ssh_screen.present? || @conversation.own_screen_for?(person)
    raise ActiveRecord::RecordNotFound unless @private_screen || @conversation.shareable_screen?

    computer = @conversation.agent.computer
    @held = computer.held?
    unless websocket?
      @waking_from_cold = @conversation.waking_from_cold? unless @held || @private_screen
      @passes = @conversation.screen_passes.live.order(:created_at) unless @private_screen
      return
    end
    return head :service_unavailable if @held
    # A websocket carries the person's cookies from any page that opens it.
    return head :forbidden unless request.origin == app_origin

    if ssh_screen
      # Older sidecars must refuse a custom port instead of opening port 22.
      binding = ssh_screen.dig(:ssh, :port) ? [ "ssh-endpoint", ssh_screen ] : ssh_screen
      open_screen(@conversation, ssh_screen: Agent::Canonical.digest(binding)) do
        @conversation.reload.ssh_screen_for(person) == ssh_screen && @conversation.agent.computer.id == computer.id
      end
    elsif retained
      open_screen(@conversation, retained: true) { @conversation.reload.retained_browser_for?(person) }
    else
      open_screen(@conversation)
    end
  end
end
