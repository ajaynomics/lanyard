class AddIntakeToAgents < ActiveRecord::Migration[8.2]
  def change
    # What the person said about their business as they signed up (SignUp#intake): its name and kind, what to take
    # first and what to know on day one. Encrypted, as her instructions are.
    add_column :agents, :intake, :text
  end
end
