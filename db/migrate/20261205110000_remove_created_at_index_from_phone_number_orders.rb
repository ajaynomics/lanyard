# The cap counts numbers held, not orders a month (PhoneNumberOrder.held).
class RemoveCreatedAtIndexFromPhoneNumberOrders < ActiveRecord::Migration[8.2]
  def change
    remove_index :phone_number_orders, :created_at
  end
end
