class AddAiAssistantSignatureToAgents < ActiveRecord::Migration[8.2]
  def change
    # Whether its email signature says "AI assistant" (Agent#email_signature). Off until its owner turns it on.
    add_column :agents, :ai_assistant_signature, :boolean, default: false, null: false
  end
end
