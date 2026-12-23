# Slack's messages: found, read, posted and scheduled.
class McpServer::Slack::Messages < McpServer::Slack::Part
  # Slack gives an app it hasn't listed 15 messages a read, about once a minute; a search has more room.
  PAGE = 15
  TS = "A message's ts, as 1734567890.123456."
  POST_AT = "2026-12-01T09:00:00-05:00"
  FORMAT = "What to post. Slack's own marks: *bold*, _italic_, and <@U0123ABC4> to mention a person."

  TOOLS = [
    tool("search_messages", READ, "Search the messages she can see in Slack, direct messages included, newest first: each one's text, " \
      "who wrote it, the conversation, its ts and a link to it. Slack's modifiers work: in:#channel, from:@name, before:2026-12-01. " \
      "Try this before read_conversation, which Slack allows about once a minute." + DATA, [ "query" ],
      query: string("What to find.", minLength: 1, maxLength: 500),
      count: count("How many, up to 100; 20 when left out.", 100), page: count("Which page of results; 1 when left out.", 100)),
    tool("read_conversation", READ, "A Slack conversation's messages, newest first: each one's ts, who wrote it, its text and " \
      "how many replies it has. With thread_ts, that thread's messages instead, oldest first. Slack may give only 15 at a time, about " \
      "once a minute: more_available says there are more, and rate_limited says how long to wait." + DATA, [ "channel" ],
      channel: channel, thread_ts: string("Read this thread. #{TS}", maxLength: 20),
      oldest: string("Only messages after this ts.", maxLength: 20), latest: string("Only messages before this ts.", maxLength: 20),
      cursor: cursor, limit: count("How many, up to 200; 15 when left out.", 200)),
    tool("send_message", WRITE, "Post a message as her in a Slack conversation, or reply in a thread. The person is asked first, unless they let it go without asking.", %w[ channel text ],
      channel: channel, text: string(FORMAT, minLength: 1, maxLength: 40_000), thread_ts: string("Reply in this thread. #{TS}", maxLength: 20)),
    tool("schedule_message", WRITE, "Schedule a message as her in a Slack conversation, up to 120 days ahead. The person is asked first, unless they let it go without asking.",
      %w[ channel text post_at ],
      channel: channel, text: string(FORMAT, minLength: 1, maxLength: 40_000),
      post_at: string("When to post it: an ISO 8601 time with its zone, as #{POST_AT}.", maxLength: 40), thread_ts: string("Reply in this thread. #{TS}", maxLength: 20))
  ].freeze

  def call(name, args)
    case name
    when "search_messages" then search(args)
    when "read_conversation" then read(args)
    when "send_message" then write("chat.postMessage", **message(args)).then { { channel: it["channel"], ts: it["ts"] } }
    when "schedule_message"
      write("chat.scheduleMessage", **message(args), post_at: post_at(args["post_at"])).then do
        { channel: it["channel"], scheduled_message_id: it["scheduled_message_id"], post_at: Time.at(it["post_at"].to_i).utc.iso8601 }
      end
    end
  end

  private
    # A conversation counts as one recipient against a self-serve workspace's daily limit, before anything is sent.
    def write(method, channel:, **params)
      @slack.reserve_recipient(channel)
      request(method, channel: channel, **params)
    end

    def search(args)
      found = request("search.messages", query: args["query"], count: (args["count"] || 20).to_i.clamp(1, 100), page: args["page"], sort: "timestamp")
      matches = found.dig("messages", "matches").to_a.map do |match|
        { ts: match["ts"], user: match["user"], name: match["username"], text: match["text"],
          channel: match.dig("channel", "id"), channel_name: match.dig("channel", "name"), link: match["permalink"] }.compact
      end
      { messages: matches, page: found.dig("messages", "paging", "page"), pages: found.dig("messages", "paging", "pages") }.compact
    end

    def read(args)
      query = { channel: args["channel"], oldest: args["oldest"], latest: args["latest"], cursor: args["cursor"], limit: limit(args, default: PAGE, max: 200) }
      found = args["thread_ts"].present? ? request("conversations.replies", **query, ts: args["thread_ts"]) : request("conversations.history", **query)
      messages = found["messages"].to_a.map do |message|
        { ts: message["ts"], user: message["user"] || message["bot_id"], text: message["text"], thread_ts: message["thread_ts"], replies: message["reply_count"] }.compact
      end
      { messages: messages, more_available: (true if found["has_more"] || next_cursor(found)), next_cursor: next_cursor(found) }.compact
    end

    def message(args) = { channel: args["channel"], text: args["text"], thread_ts: args["thread_ts"].presence }.compact

    # Slack takes a Unix time. One without its zone would be read in the server's, hours from what the person meant.
    def post_at(time)
      raise ArgumentError unless time.to_s.match?(/(Z|[+-]\d\d:?\d\d)\z/i)
      Time.iso8601(time).to_i
    rescue ArgumentError
      raise DurableAssistants::Slack::Error, "post_at must be an ISO 8601 time with its zone, as #{POST_AT}."
    end
end
