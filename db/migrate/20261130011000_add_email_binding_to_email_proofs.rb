class AddEmailBindingToEmailProofs < ActiveRecord::Migration[8.2]
  def change
    add_column :email_proofs, :email_binding, :string
  end
end
