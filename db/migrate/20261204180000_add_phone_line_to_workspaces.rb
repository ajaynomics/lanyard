class AddPhoneLineToWorkspaces < ActiveRecord::Migration[8.2]
  def change
    add_column :workspaces, :phone_line, :string
    add_index :workspaces, :phone_line, unique: true
  end
end
