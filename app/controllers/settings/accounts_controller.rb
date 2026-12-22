# You: who is signed in, the name the app calls them by, whether their threads show the assistant's work
# (User#show_work), and signing out.
class Settings::AccountsController < ApplicationController
  layout "settings"

  def show
  end

  def update
    if Current.user.update(user_params)
      saved settings_account_path
    else
      render :show, status: :unprocessable_entity
    end
  end

  private
    def user_params = params.expect(user: %i[ name show_work ])
end
