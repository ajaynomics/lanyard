# What the card for a write in Slack shows the person: names where the call has
# only Slack's ids, looked up with her own sign-in and never taken from the
# agent. An id Slack won't name is shown as it is, so the card can still be
# answered.
class McpServer::Slack::Card
  def initialize(slack, arguments, zone)
    @slack, @arguments, @zone = slack, arguments, zone
  end

  def to_h
    Tool::DeletePreview.found(title: nil, fields: {
      "To" => @arguments["channel"]&.then { conversation(it) }, "With" => Array(@arguments["users"]).map { person(it) }.join(", "),
      "Text" => @arguments["text"], "Goes at" => @arguments["post_at"]&.then { Tool::DeletePreview.format_due(it, @zone) || it },
      "In a thread" => ("Yes" if @arguments["thread_ts"].present?) })
  end

  private
    def conversation(id)
      named(id) do
        channel = @slack.request("conversations.info", channel: id)["channel"].to_h
        if channel["is_im"] then "#{person(channel["user"])} (direct message)"
        # Slack names one after its people: mpdm-maya--sam-1.
        elsif channel["is_mpim"] then "Group message with #{channel["name"].to_s.delete_prefix("mpdm-").sub(/-\d+\z/, "").split("--").join(", ")}"
        elsif channel["name"].present? then "##{channel["name"]}"
        end
      end
    end

    def person(id)
      named(id) { @slack.request("users.info", user: id)["user"].to_h.then { it["real_name"].presence || it["name"].presence } }
    end

    def named(id)
      yield || id
    rescue DurableAssistants::Slack::Error, McpServer::Unreachable => problem
      # A lapsed sign-in is expected: the call itself asks for a new one.
      Rails.error.report(problem, handled: true) unless problem.is_a?(McpServer::Unreachable)
      id
    end
end
