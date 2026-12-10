class CreatePhoneNumberOrders < ActiveRecord::Migration[8.2]
  def change
    create_table :phone_number_orders do |t|
      t.references :agent, foreign_key: { on_delete: :nullify }
      t.string :number, null: false
      t.string :state, null: false, default: "ordering"
      t.string :detail
      t.timestamps
      t.index :created_at
    end
  end
end
