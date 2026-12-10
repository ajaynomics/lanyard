class AddModelLimits < ActiveRecord::Migration[8.2]
  def change
    # What each model may do for a person, a workspace or one agent (ModelLimits): none until someone sets one.
    %i[ users workspaces agents ].each { add_column it, :model_limits, :json, default: {}, null: false }
  end
end
