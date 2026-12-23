# A Slack workspace read and written as the person, through Slack's Web API
# (DurableAssistants::Slack) with the user token its sign-in keeps
# (McpServer::SlackSignIn), answered here as Clio's and X's are: Slack lets
# only listed apps use its MCP server. The token, encrypted on the connector,
# never reaches an agent.
#
# Each of PARTS lists its own tools and runs them. A message asks the person
# first, on a card that names where it goes (Card), unless they let it send
# without asking: Always, or approving everything. Opening a conversation sends
# nothing, so only a connector set to ask before every write asks for it.
class McpServer::Slack
  Api = DurableAssistants::Slack
  URL = Api::API
  PARTS = [ Messages, Conversations, People ].freeze
  TOOLS = PARTS.flat_map { it::TOOLS }.freeze
  WRITES = TOOLS.reject { it.dig("annotations", "readOnlyHint") }.pluck("name").freeze

  SLOW_DOWN = "Slack is limiting how often this can be read. Use search_messages, which has more room, or read again after " \
    "the wait, and tell the person which."

  def self.slack?(url) = url.to_s == URL

  def initialize(server)
    @server = server
  end

  # One tool call, answered as an MCP server would: structured content, or an error the model reads.
  def call_tool(name, arguments)
    raise McpServer::SignInNeeded, "#{@server} needs you to sign in." unless @server.signed_in?
    part = PARTS.find { |listed| listed::TOOLS.any? { it["name"] == name } } or return failed("#{@server} has no tool #{name}.")
    answered part.new(self).call(name, arguments.to_h.stringify_keys)
  rescue Api::RateLimited => limit
    # A write held back must never read as done.
    return failed("Slack is limiting how often this can be done, so nothing was done. Try again after #{limit.seconds} seconds.") if name.in?(WRITES)
    answered(rate_limited: true, retry_after_seconds: limit.seconds, guidance: SLOW_DOWN)
  rescue Api::Unanswered => problem
    failed(name.in?(WRITES) ? "#{problem.message}. It may have gone through: look in Slack before trying again." : problem.message)
  rescue Api::Error => problem
    failed(problem.message)
  end

  # What the card for a write shows the person (Tool::Mcp::Call#preview).
  def preview(arguments, zone:) = Card.new(self, arguments.to_h.stringify_keys, zone).to_h

  # Refuses (Tool::Refusal) a conversation new to a self-serve workspace once the day's new recipients are used up.
  def reserve_recipient(channel)
    Workspace::OutboundContact.reserve(@server.workspace, [ "slack:#{@server.oauth_tokens["team_id"]}:#{channel}" ])
  end

  # One Web API method with her token. A token about to lapse is renewed first
  # (McpServer::Renewal); one Slack turns away is renewed once and tried again.
  def request(method, **params)
    @server.refuse_while_held
    renewal = McpServer::Renewal.new(@server)
    renewal.renew
    token = @server.oauth_tokens["access_token"]
    begin
      Api.request(token, method, params)
    rescue Api::Unauthorized
      raise McpServer::SignInNeeded, "#{@server} needs you to sign in again." if @server.oauth_tokens["refresh_token"].blank?
      renewal.renew(rejected: token)
      Api.request(@server.oauth_tokens["access_token"], method, params)
    end
  end

  private
    def answered(content) = { "structuredContent" => content.as_json, "content" => [ { "type" => "text", "text" => content.to_json } ] }
    def failed(message) = { "isError" => true, "content" => [ { "type" => "text", "text" => message } ] }
end
