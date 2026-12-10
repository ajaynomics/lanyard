# A person's mobile number for approvals by text, and each approval card texted to it.
class CreateApprovalPhonesAndApprovalTexts < ActiveRecord::Migration[8.2]
  def change
    create_table :approval_phones do |t|
      t.references :user, null: false, foreign_key: true, index: { unique: true }
      t.string :number, null: false
      t.references :agent, null: false, foreign_key: true
      t.string :code
      t.datetime :code_sent_at
      t.integer :attempts, null: false, default: 0
      t.datetime :confirmed_at
      t.timestamps
    end
    add_index :approval_phones, :number

    create_table :approval_texts do |t|
      t.references :invocation, null: false, foreign_key: true
      t.references :user, null: false, foreign_key: true
      t.references :agent, null: false, foreign_key: true
      t.string :code, null: false
      t.string :version, null: false
      t.integer :attempts, null: false, default: 0
      t.datetime :expires_at, null: false
      t.datetime :answered_at
      # voip.ms's id for the newest reply read, so none is read twice.
      t.bigint :last_reply_id
      t.timestamps
    end
    add_index :approval_texts, %i[ invocation_id user_id ], unique: true
    add_index :approval_texts, %i[ user_id agent_id id ]
  end
end
