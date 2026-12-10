class CreateOutboundCalls < ActiveRecord::Migration[8.2]
  def change
    create_table :outbound_calls do |t|
      t.references :invocation, null: false, foreign_key: true, index: { unique: true }
      t.string :key, null: false, index: { unique: true }
      t.text :purpose, null: false
      t.text :transcript
      t.string :recording
      t.string :failure
      t.datetime :ended_at
      t.datetime :reported_at
      t.timestamps
    end
  end
end
