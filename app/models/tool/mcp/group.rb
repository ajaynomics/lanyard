# One Google tool across an agent's connectors of one kind (McpServer::Google.kind):
# two Gmail accounts give one search_threads, named mcp__gmail__search_threads,
# with an account argument saying which. The connectors don't change: each
# keeps its own sign-in, scope and switches, and a call runs, asks, and is
# allowed "Always" as that connector's own tool (Tool::Mcp), so an answer for
# one account never covers another.
class Tool::Mcp::Group
  attr_reader :kind, :servers, :members

  # servers: the group's connectors, in name order; members: the Tool::Mcp
  # of one listing on those that offer it (their scope allows it, and it is
  # switched on), in the same order.
  def initialize(kind, servers, members)
    @kind, @servers, @members = kind, servers, members
  end

  def listing = members.first.listing
  def connector = kind.to_s
  def tool_name = "mcp__#{kind}__#{members.first.tool_name.delete_prefix("mcp__#{members.first.server.name}__")}"

  # Tool search shows the first line, not the account schema.
  def description
    names = members.map { it.server.name }.join(", ")
    "#{members.first.description.squish} Use account to choose a connector: #{names}. If omitted, uses #{default}."
  end

  # The connector's name stands for its account: the person chose it, and it
  # is known without asking Google while each message's tools are built.
  def schema
    base = members.first.schema
    # Keep the ordinary account choices; a delegated grant advertises only what it offers.
    names = servers.reject { |server| server.gmail_grant? && members.none? { it.server == server } }.map(&:name)
    account = { "type" => "string", "enum" => names,
      "description" => "Which account's connector: #{names.join(', ')}. #{default} when left out." }
    base.merge("properties" => base["properties"].merge("account" => account))
  end

  def declaration = { name: tool_name, description: description, parameters: schema, files: members.first.files_declaration }.compact
  def files_limits = members.first.files_limits
  def drive_upload? = members.first.drive_upload?

  def errors_for(values)
    values = values.to_h
    return [ "#{values['account']} can't #{listing['name']}: its sign-in doesn't allow it, or it is switched off there" ] unless member(values)
    JSONSchemer.schema(schema, regexp_resolver: "ecma").validate(values).map { it["error"] }
  end

  # The call's connector: the account it names, or the first that has the tool.
  def member(arguments)
    name = arguments.to_h.stringify_keys["account"].presence || default
    members.find { it.server.name == name }
  end

  # It asks where any account's own tool does (one set to ask before every write, say); each call asks as its account's.
  def asks = (:approval if members.any?(&:asks))
  def asks_with_guests? = members.first.asks_with_guests?
  def asks_outside? = members.first.asks_outside?
  # Any account set to ask before every write (Tool::Mcp#asks_every_write?): each call still asks as its own account's.
  def even_approving_everything? = members.any?(&:even_approving_everything?)
  def every_time? = even_approving_everything?
  def always? = !every_time?
  def label = "#{listing['name'].to_s.humanize(capitalize: false)} (#{kind})"
  def effect = :external

  # The card says which account a call will act as.
  def approval_title(arguments)
    "Allow #{listing['name'].to_s.humanize(capitalize: false)} as #{member(arguments)&.server&.name || arguments.to_h['account']}?"
  end

  def approval_note(arguments) = member(arguments)&.approval_note(arguments)

  def new(invocation)
    (tool = member(invocation.call_arguments)) ? Call.new(invocation, tool) : Gone.new(invocation)
  end

  # A call of the chosen connector's own tool; account is this group's, not Google's.
  class Call < Tool::Mcp::Call
    def call(**arguments) = super(**arguments.except(:account))
  end

  # The account was signed out, switched off or removed since the call was made.
  class Gone < Tool
    def permitted? = false
    def asks = nil
  end

  private
    def default = members.first.server.name
end
