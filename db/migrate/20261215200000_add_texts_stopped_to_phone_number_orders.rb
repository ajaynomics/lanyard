# Who texted STOP to a number while it is a spare (PhoneNumberOrder#texts_stopped?).
# The list moves with the number: onto the spare when its agent goes, onto the
# agent who takes it next, so only one record ever holds it.
class AddTextsStoppedToPhoneNumberOrders < ActiveRecord::Migration[8.2]
  def change
    add_column :phone_number_orders, :texts_stopped, :json, default: [], null: false
  end
end
