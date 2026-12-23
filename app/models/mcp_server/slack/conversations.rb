# Slack's conversations: its channels, group messages and direct messages.
class McpServer::Slack::Conversations < McpServer::Slack::Part
  KINDS = "public_channel,private_channel,mpim,im".freeze

  TOOLS = [
    tool("list_conversations", READ, "The Slack workspace's public channels, each saying whether she is a member, and the private channels, " \
      "group messages and direct messages she is in: each one's id, name and kind, and for a direct message the person's id.",
      cursor: cursor, limit: count("How many, up to 200; 100 when left out.", 200)),
    tool("open_conversation", WRITE, "Open a direct message with one person, or a group message with up to 8, and get its id to read or post in. " \
      "One already open comes back as it is. Look in list_conversations or a search first. It posts nothing.", [ "users" ], asks: false,
      users: { "type" => "array", "minItems" => 1, "maxItems" => 8, "description" => "The people's ids, as U0123ABC4, from a search or a conversation.",
        "items" => { "type" => "string", "pattern" => "^[UW][A-Z0-9]{2,20}$" } })
  ].freeze

  def call(name, args)
    case name
    when "list_conversations" then list(args)
    when "open_conversation" then { channel: request("conversations.open", users: Array(args["users"]).join(",")).dig("channel", "id") }
    end
  end

  private
    def list(args)
      found = request("conversations.list", types: KINDS, exclude_archived: true, limit: limit(args, default: 100, max: 200), cursor: args["cursor"])
      listed = found["channels"].to_a.map do |channel|
        { id: channel["id"], name: channel["name"], kind: kind(channel), member: channel["is_member"], user: channel["user"] }.compact
      end
      { conversations: listed, next_cursor: next_cursor(found) }.compact
    end

    # A group message says it is private too.
    def kind(channel)
      if channel["is_im"] then "direct message"
      elsif channel["is_mpim"] then "group message"
      elsif channel["is_private"] then "private channel"
      else "channel"
      end
    end
end
