# Represent a row already present before the operation under test. Creating
# it through Agent would exercise address reservation before the test could
# reach a list query or sign-in on an existing store.
module StoredAgentTestHelper
  def stored_agent(user, name:, email_name:, former_email_names: [])
    agents = user.personal_workspace.agents
    id = agents.insert!({ user_id: user.id, name: name, email_name: email_name,
      former_email_names: former_email_names, instructions: "Help the person.", model: Agent.models.first },
      returning: %w[ id ]).rows.sole.sole
    agents.find(id)
  end
end
