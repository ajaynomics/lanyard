class AddAccountOwnership < ActiveRecord::Migration[8.2]
  # SQLite rebuilds workspaces to add the foreign key. It cannot disable
  # cascades inside an outer transaction (see AddPayerToWorkspaces).
  disable_ddl_transaction!

  def change
    create_table :accounts do |t|
      t.string :name, null: false
      t.timestamps
    end

    create_table :account_memberships do |t|
      t.references :account, null: false, index: false, foreign_key: { on_delete: :cascade }
      t.references :user, null: false, foreign_key: { on_delete: :cascade }
      t.string :role, null: false
      t.timestamps
      t.index %i[ account_id user_id ], unique: true
      t.check_constraint "role IN ('owner', 'member')", name: "account_membership_role"
    end

    add_reference :workspaces, :account, null: true, foreign_key: true
  end
end
