# The person's own Link wallet (User::Wallet, docs/payments.md): connected by
# Link's device sign-in, which shows a phrase to enter at Link, then asks Link
# whether they did; or disconnected, at Link too.
class Settings::WalletsController < ApplicationController
  layout "settings"

  before_action -> { head :not_found unless DurableAssistants::Link.configured? }

  rescue_from DurableAssistants::Link::Error do |error|
    Rails.error.report(RuntimeError.new("Wallet Link request failed (#{error.class.name})"), handled: true, context: { user_id: Current.user&.id })
    redirect_to settings_wallet_path, alert: error.message, status: :see_other
  end

  def show
  end

  # Connect Link, or Start again: a wallet already connected, by another tab
  # or a page left open since, stays as it is rather than adding a second
  # connection at Link (User::Wallet#start_wallet_sign_in!).
  def create
    if Current.user.wallet_connected?
      redirect_to settings_wallet_path, notice: "Your Link wallet is already connected.", status: :see_other
    elsif Current.user.start_wallet_sign_in!
      redirect_to settings_wallet_path, notice: "Connected. Agents you switch Pay by card on for can ask to pay.", status: :see_other
    else
      redirect_to settings_wallet_path, status: :see_other
    end
  end

  def update
    if Current.user.finish_wallet_sign_in!
      redirect_to settings_wallet_path, notice: "Connected. Agents you switch Pay by card on for can ask to pay.", status: :see_other
    else
      redirect_to settings_wallet_path, alert: "Link hasn’t had the phrase yet. Enter it on Link’s page, then press Done again.", status: :see_other
    end
  end

  def destroy
    Current.user.disconnect_wallet!
    redirect_to settings_wallet_path, notice: "Disconnected.", status: :see_other
  end
end
