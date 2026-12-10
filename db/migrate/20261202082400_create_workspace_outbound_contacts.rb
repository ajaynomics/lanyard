class CreateWorkspaceOutboundContacts < ActiveRecord::Migration[8.2]
  def change
    create_table :workspace_outbound_contacts do |t|
      t.references :workspace, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.string :recipient_key, limit: 64, null: false
      t.datetime :created_at, null: false

      t.index %i[ workspace_id recipient_key ], unique: true
      t.index %i[ workspace_id created_at ]
    end
  end
end
