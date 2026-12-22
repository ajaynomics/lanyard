# The checklist (steps, agent/steps.mjs) is on for each agent made from now on, as the other abilities are. Agents
# already made keep what they have; each owner can switch it on in Tools.
class AddStepsToAgentCapabilitiesDefault < ActiveRecord::Migration[8.2]
  def change
    change_column_default :agents, :capabilities, from: %w[ codemode subagents web_search ], to: %w[ codemode subagents web_search steps ]
  end
end
