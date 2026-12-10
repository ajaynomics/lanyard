class AddAskedToInvocations < ActiveRecord::Migration[8.2]
  def change
    add_column :invocations, :asked, :string
  end
end
