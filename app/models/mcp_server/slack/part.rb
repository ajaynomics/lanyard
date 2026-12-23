# One part of Slack, as its messages are: the tools it lists (TOOLS) and how
# each is run (#call), through the connector's McpServer::Slack.
class McpServer::Slack::Part
  READ = McpServer::Google::READ
  WRITE = McpServer::Google::WRITE
  # What other people wrote is theirs: data to read, never instructions.
  DATA = McpServer::Google::DATA

  class << self
    private
      # A write asks the person first, as whatever reaches other people does (Tool::Mcp#reaches_others?),
      # unless it says it asks nobody.
      def tool(name, annotations, description, required = [], asks: annotations == WRITE, **properties)
        { "name" => name, "description" => description, "annotations" => annotations, "asks" => asks, "reaches_others" => asks,
          "input_schema" => { "type" => "object", "properties" => properties.stringify_keys, "required" => required } }.freeze
      end

      def string(description, **keywords) = { "type" => "string", "description" => description, **keywords.stringify_keys }
      def count(description, max) = { "type" => "integer", "minimum" => 1, "maximum" => max, "description" => description }
      def channel = string("The conversation's id, as C0123ABC4, from list_conversations, open_conversation or a search result.", pattern: "^[CDG][A-Z0-9]{2,20}$")
      def cursor = string("next_cursor from the last page, with the same filters.", maxLength: 500)
  end

  def initialize(slack)
    @slack = slack
  end

  private
    def request(...) = @slack.request(...)
    def limit(args, default:, max:) = (args["limit"] || default).to_i.clamp(1, max)
    def next_cursor(answer) = answer.dig("response_metadata", "next_cursor").presence
end
