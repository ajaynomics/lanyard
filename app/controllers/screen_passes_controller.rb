# A one-time link to a conversation's screen, opened by someone not signed in
# here (ScreenPass): the page, the websocket it opens at the same address, and
# the visitor's Done. Open to the internet, so rate limited
# (docs/open-routes.md); the link's token is the whole claim, and the first
# device to press its button keeps it, by a key in an encrypted cookie.
# Opening the link claims nothing: a link in a text is fetched by link
# previews before the person taps it, and the first to claim it would keep it.
class ScreenPassesController < ApplicationController
  include ScreenRelay

  allow_unauthenticated_access
  rate_limit to: 30, within: 1.minute, name: "screen_passes"
  # The link's address goes to no other site. Not no-referrer: from such a
  # page a browser posts its form with Origin "null", and Rails refuses Done.
  before_action { response.set_header("Referrer-Policy", "same-origin") }
  before_action :set_pass

  def show
    return over(:unknown) unless @pass
    if websocket?
      return head :not_found unless @pass.live? && @pass.viewer?(viewer_key)
      return head :service_unavailable if held?
      return head :forbidden unless request.origin == app_origin
      return open_screen(@conversation) { @pass.reload.live? }
    end

    return over(@pass.why_over) unless @pass.live?
    unless @pass.viewer?(viewer_key)
      return elsewhere if @pass.opened_at
      return render :claim
    end
    @held = held?
    @waking_from_cold = @conversation.waking_from_cold? unless @held
  end

  # The button: the first device to press it keeps the link. The device
  # that holds it already is the same device.
  def claim
    return over(@pass.why_over) unless @pass.live?
    unless @pass.viewer?(viewer_key)
      key = @pass.open! or return elsewhere
      cookies.encrypted[cookie_name] = { value: key, expires: @pass.expires_at, httponly: true, same_site: :strict, secure: request.ssl? }
    end
    redirect_to screen_pass_path(params[:token]), status: :see_other
  end

  def destroy
    return head :not_found unless @pass.viewer?(viewer_key)
    @pass.end!
    cookies.delete(cookie_name)
  end

  private
    # A token no pass has is not found, but for its page, which reads as an ended link's (#show).
    def set_pass
      @pass = ScreenPass.find_by_token(params[:token]) # tenancy-ok: the token is the visitor's whole claim, to one pass
      raise ActiveRecord::RecordNotFound unless @pass || (action_name == "show" && !websocket?)
      @conversation = @pass&.conversation
    end

    def held? = @conversation.agent.computer&.held? || !@conversation.shareable_screen?

    def cookie_name = "screen_pass_#{@pass.id}"

    def viewer_key = cookies.encrypted[cookie_name]

    # Over, by time, by Done or by its owner, or never a link: one page, the same for each, naming no one. Its
    # page answers 200, to a GET or a link checker's HEAD, as a carrier's reviewer opens a filed sample link
    # (Telnyx::CampaignPayload); the button, pressed late, is refused.
    def over(why)
      @why = why
      render :over, status: request.get? || request.head? ? :ok : :gone
    end

    # Opened already, on another device.
    def elsewhere = render(:elsewhere, status: :gone)
end
