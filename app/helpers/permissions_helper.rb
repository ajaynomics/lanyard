module PermissionsHelper
  KINDS = { "send_email" => "Email", "send_text" => "Text" }.freeze
  SLACK = { "send_message" => "Send Slack messages to anyone", "schedule_message" => "Schedule Slack messages to anyone" }.freeze

  # An Always as a self-serve owner reads it, in the approved words: "Email
  # anyone", "Text (647) 555-0123". Any other kind she never sees by our name
  # for it, and a rule keeps no link to the card it was answered on.
  def always_in_words(permission)
    kind = KINDS[permission.tool_name] or return slack_always(permission) || "Something else, always"
    "#{kind} #{permission.every_call? ? "anyone" : Workspace::Contact.label(permission.recipient)}"
  end

  private
    def slack_always(permission)
      name, tool = permission.tool_name[/\Amcp__(.+)\z/, 1]&.split("__", 2)
      SLACK[tool] if tool && permission.agent.workspace.mcp_servers.any? { it.name == name && it.slack? }
    end
end
