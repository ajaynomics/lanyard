# Ask #20: each time an install admin opens an agent's thread, who, which,
# when and why. Kept when the agent or the person goes.
class CreateAgentAdminViews < ActiveRecord::Migration[8.2]
  def change
    create_table :agent_admin_views do |t|
      t.references :agent, foreign_key: { on_delete: :nullify }
      t.string :agent_name, null: false
      t.references :user, foreign_key: { on_delete: :nullify }
      t.string :email, null: false
      t.text :reason, null: false
      t.datetime :created_at, null: false
    end
  end
end
