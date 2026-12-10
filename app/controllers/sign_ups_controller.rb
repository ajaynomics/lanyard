# Signing up on one card (SignUp), where an install has it: sign-in sends a
# new person here instead of the username page (Authentication#start_session_for),
# and the card sends them home, to her card. The rest goes by text and email:
# the welcome email links the sign-up page with the code box (/setup). Anyone else is sent home.
class SignUpsController < ApplicationController
  # Each card saved may order a number.
  rate_limit to: 5, within: 10.minutes, only: :update, by: -> { Current.user.id }

  skip_before_action :hold_for_the_sign_up_card
  before_action { redirect_to root_path, status: :see_other unless SignUp.for?(Current.user) }

  def edit
    @sign_up = SignUp.new(Current.user)
  end

  # Their agents' zone is their street address's (PhoneNumberOrder::Place.address_time_zone); with none it can name,
  # the one the browser reported, as claiming a username takes it (UsernamesController); else their cell's
  # (PhoneNumberOrder::Place.time_zone), else the starter's stays.
  def update
    @sign_up = SignUp.new(Current.user, params.expect(sign_up: [ :agent_name, :name, :email, :username, :number, :address, :emergency_notice, :terms,
      :business_name, :business_kind, :day_one, take_first: [] ]))
    if @sign_up.save
      Current.user.take_address_time_zone ||
        Current.user.take_time_zone(params[:time_zone]) ||
        Current.user.take_time_zone(PhoneNumberOrder::Place.time_zone(Current.user.approval_phone&.number))
      redirect_to root_path, notice: "Signed. Check your email for what comes next.", status: :see_other
    else
      render :edit, status: :unprocessable_entity
    end
  end
end
