class CreateWorkspaceApprovalChanges < ActiveRecord::Migration[8.2]
  def change
    create_table :workspace_approval_changes do |t|
      t.references :workspace, null: false, index: false, foreign_key: { on_delete: :cascade }
      t.references :agent, foreign_key: { on_delete: :cascade }
      t.references :changed_by, foreign_key: { to_table: :users, on_delete: :nullify }
      t.string :alias_email
      t.string :field, null: false
      t.string :old_value
      t.string :new_value
      t.datetime :created_at, null: false
      t.index %i[ workspace_id agent_id created_at id ], name: "index_workspace_approval_changes_on_history"
    end
  end
end
