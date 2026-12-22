# Pages a self-serve owner has no way to (SettingsHelper#agent_sections; her account is her one workspace) are not
# found for her, nor what they post: `hidden_in_self_serve` where the gate stood, so it runs where it did among the
# controller's callbacks. The workspace is the section's agent's (AgentSettings sets @agent first), or the one given.
module SelfServeHidden
  extend ActiveSupport::Concern

  class_methods do
    def hidden_in_self_serve(workspace = -> { @agent.workspace }, **options)
      before_action(**options) { raise ActiveRecord::RecordNotFound if instance_exec(&workspace).self_serve? }
    end
  end
end
