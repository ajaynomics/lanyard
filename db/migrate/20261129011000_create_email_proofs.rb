class CreateEmailProofs < ActiveRecord::Migration[8.2]
  def change
    create_table :email_proofs do |t|
      t.string :email, null: false
      t.string :purpose, null: false
      t.string :token_digest, null: false
      t.datetime :expires_at, null: false
      t.datetime :consumed_at
      t.timestamps

      t.index :token_digest, unique: true
    end
  end
end
