# Signs one of the agent's connectors out, as its page's Sign out does
# (Connectors::SignInsController): its tokens go, its settings stay, and a
# link from link_to_connect connects it again. Any person who may answer the
# agent's cards approves every one, never "Always", unless the workspace
# approves everything, where it runs unasked.
class Tool::DisconnectConnector < Tool
  description "Disconnect one of your connectors: its sign-in ends and its tools go until your owner connects it again " \
    "(link_to_connect). A person approves it first, every time, unless your workspace approves everything."
  argument :name, :string, min_length: 1, max_length: 200, description: "The connector's name, as your tools name it (mcp__<name>__...)."
  asks :approval, every_time: true

  def refusal
    connector = self.connector
    name = arguments["name"]
    if connector.nil? then "You have no connector named #{name}."
    elsif connector.install || connector.gmail_grant? then "#{name} is not yours to disconnect; your owner can, from its page."
    elsif connector.authorized_by_header? then "#{name} has no sign-in to end; your owner can switch it off."
    elsif !connector.signed_in? then "#{name} is not connected."
    end
  end

  def approval_title(arguments) = "Let #{agent} disconnect #{arguments["name"]}?"

  def approval_note(arguments)
    "Its sign-in ends and its tools go until you connect it again. Nothing else about it changes."
  end

  def call(name:, **)
    raise Refusal, refusal if refusal
    connector.with_lock { connector.sign_out }
    { disconnected: connector.name }
  end

  private
    def connector = @connector ||= conversation.connectors.find { it.name == arguments["name"] }
end
