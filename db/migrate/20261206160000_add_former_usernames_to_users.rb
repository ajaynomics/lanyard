# Handles a person has left (User), so their agents' old addresses still
# reach them (Agent.addressed_by_handle). Every row starts with none.
class AddFormerUsernamesToUsers < ActiveRecord::Migration[8.2]
  def change
    add_column :users, :former_usernames, :json, default: [], null: false
  end
end
