# The people in a Slack workspace.
class McpServer::Slack::People < McpServer::Slack::Part
  TOOLS = [
    tool("get_user", READ, "One Slack person by id: name, display name, title, time zone, and whether it is a bot.", [ "user" ],
      user: string("Their id, as U0123ABC4.", pattern: "^[UW][A-Z0-9]{2,20}$"))
  ].freeze

  def call(_name, args)
    user = request("users.info", user: args["user"])["user"].to_h
    { user: { id: user["id"], name: user["real_name"].presence || user["name"], display_name: user.dig("profile", "display_name").presence,
      title: user.dig("profile", "title").presence, time_zone: user["tz"], bot: user["is_bot"] }.compact }
  end
end
