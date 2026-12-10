# The name a person goes by. Sign-in sends someone without one here first
# (Authentication#start_session_for), then on to where they were going;
# Settings (You) links here to change it.
class UsernamesController < ApplicationController
  # Typing a username asks again with it (settings/handle_controller.js), and the form says whether it is free.
  def edit
    @starter = Current.user.starter unless Current.user.username_in_database
    Current.user.username = params[:username].presence if params.key?(:username)
    Current.user.username ||= Current.user.username_suggestions.first
    Current.user.validate if Current.user.username
  end

  # The first username claimed is the end of signing up: the starter takes the name the person gives it and the
  # zone the browser reported, so a time the person gives it is theirs. Changing it later, from Settings, leaves
  # the agent alone.
  def update
    signing_up = Current.user.username_in_database.nil?
    @starter = Current.user.starter if signing_up
    User.transaction do
      Current.user.update!(params.expect(user: [ :username ]))
      @starter.name_at_sign_up!(params.expect(agent: [ :name ])[:name]) if @starter && params.key?(:agent)
    end
    Current.user.take_time_zone(params[:time_zone]) if signing_up
    # Next, their mobile, for a number near it, while the starter still has none.
    if signing_up && @starter && @starter.phone_number.nil? && PhoneNumberOrder.on?
      redirect_to edit_mobile_path, status: :see_other
    else
      redirect_to session.delete(:return_to) || settings_account_path, status: :see_other
    end
  rescue ActiveRecord::RecordInvalid
    render :edit, status: :unprocessable_entity
  rescue ActiveRecord::RecordNotUnique
    Current.user.errors.add(:username, :taken, message: "is taken")
    render :edit, status: :unprocessable_entity
  end
end
