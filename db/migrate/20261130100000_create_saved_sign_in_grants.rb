class CreateSavedSignInGrants < ActiveRecord::Migration[8.2]
  def change
    create_table :saved_sign_in_grants do |t|
      t.references :workspace, null: false, foreign_key: true
      t.references :agent, null: false, foreign_key: true
      t.references :grantor, null: false, foreign_key: { to_table: :users }
      t.string :vault_scope, null: false
      t.string :vault_item_id, null: false
      t.string :saved_site_origin, null: false
      t.text :item_name, null: false
      t.timestamps

      t.index %i[agent_id workspace_id vault_scope vault_item_id saved_site_origin], unique: true
    end
    add_column :invocations, :saved_sign_in_check, :json
  end
end
