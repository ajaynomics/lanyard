# You: who is signed in, the name the app calls them by, their street address (which sets their time zone),
# and signing out.
class Settings::AccountsController < ApplicationController
  layout "settings"

  def show
  end

  def update
    if Current.user.update(user_params)
      return saved settings_account_path unless user_params.key?(:address)

      # An address naming no zone keeps the one she had (User#take_address_time_zone): then the notice names none.
      redirect_to settings_account_path, notice: address_saved(Current.user.take_address_time_zone), status: :see_other
    else
      render :show, status: :unprocessable_entity
    end
  end

  private
    def user_params = params.expect(user: [ :name, :address ])

    # The zone in words, and the page with her time zone by the name her settings list it under: her name
    # (settings/_nav). A self-serve owner's also names the field (agents/show).
    def address_saved(zone)
      return "Saved." unless zone
      starter = Current.user.starter
      page = starter&.name
      where = starter.workspace.self_serve? ? "in “#{page}”, under “Her time zone”" : "in #{page}" if page
      [ "Saved. Your time zone is now #{PhoneNumberOrder::Place.zone_words(zone)}.", ("Not right? Change it #{where}." if page) ].compact.join(" ")
    end
end
