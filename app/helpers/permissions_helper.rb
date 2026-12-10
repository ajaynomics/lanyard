module PermissionsHelper
  KINDS = { "send_email" => "Email", "send_text" => "Text" }.freeze

  # An Always as a self-serve owner reads it, in the approved words: "Email
  # anyone", "Text (647) 555-0123". Any other kind she never sees by our name
  # for it, and a rule keeps no link to the card it was answered on.
  def always_in_words(permission)
    kind = KINDS[permission.tool_name] or return "Something else, always"
    "#{kind} #{permission.every_call? ? "anyone" : Workspace::Contact.label(permission.recipient)}"
  end
end
