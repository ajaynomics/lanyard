module ConversationsHelper
  # The sidebar's least and most width, in rem, as its edge is dragged
  # (sidebar_resize_controller.js); layout.css holds it between them too.
  def sidebar_widths = 14..28

  # The width the person dragged the sidebar to, from its cookie, so the page
  # is drawn at it rather than jumping to it once the script runs.
  def sidebar_width_style
    width = cookies[:sidebar_width].to_s
    "--sidebar-width: #{width.to_i}px" if width.match?(/\A\d{2,4}\z/)
  end

  # Only the ids of branches in the rendered tree can affect its open state.
  def collapsed_agent_groups
    value = cookies[:collapsed_agents].to_s
    value.bytesize <= 1_919 ? value.split("|").first(96).select { it.match?(/\A[1-9]\d{0,18}\z/) }.to_set : Set.new
  end

  # When a row last changed, short enough that the name keeps the room: "now",
  # "4m", "3h" today, "Tue" this week, "Nov 4" this year, "11/4/25" before.
  # local_time_controller.js keeps the same rules in the reader's own zone and
  # moves them on; this is what shows before it runs, and after a broadcast
  # row is morphed in. The full time is in its title.
  def list_time(at, now: Time.current)
    ago = now - at
    days = (now.to_date - at.to_date).to_i
    if ago < 1.minute then "now"
    elsif ago < 1.hour then "#{(ago / 1.minute).floor}m"
    elsif days.zero? then "#{(ago / 1.hour).floor}h"
    elsif days < 7 then at.strftime("%a")
    elsif at.year == now.year then at.strftime("%b %-d")
    else at.strftime("%-m/%-d/%y")
    end
  end

  # A turn's time, empty until thread_times writes it in the reader's own zone:
  # Rails knows only UTC.
  def message_time(message)
    tag.time class: "message__time", datetime: message.created_at.iso8601
  end

  # A list row's line of the newest words (Conversation.with_preview): a
  # skill as its name, an outside message with its sender, a reply without
  # its tool markers, on one line. A self-serve thread with none yet opens with
  # her greeting (conversations/_empty), so its row says that, not that it is empty.
  def message_preview(conversation)
    agent = conversation.agent
    preview_of(conversation.preview.to_s, empty: (Conversation::Opening.new(agent).greeting if agent.workspace.self_serve?))
  end

  # The row's line: what needs the person, why it stopped, what it is doing, else the newest words.
  def standing_line(conversation, standing, waiting_for = nil)
    case standing
    when "needs_you" then waiting_for || message_preview(conversation)
    when "error"
      words = failure_text(conversation.failure, conversation)
      Conversation::Failure.computer_stopped?(conversation.failure, conversation) ? words : "Couldn’t finish: #{words}"
    when "working" then conversation.current_tool ? "Using #{tool_label(conversation.current_tool)}…" : "Working…"
    when "unknown" then "Checking run status"
    when "stopped" then "Its computer is off"
    else message_preview(conversation)
    end
  end

  # The marker's words, for a pointer's tooltip and a screen reader.
  def standing_title(conversation, standing, waiting_for = nil)
    case standing
    when "needs_you" then "Needs you: #{waiting_for || "waiting for your answer"}"
    when "error"
      words = failure_text(conversation.failure, conversation)
      Conversation::Failure.whole?(conversation.failure, conversation) ? words : "Stopped by an error: #{words}"
    when "unread" then "New reply"
    when "working" then conversation.current_tool ? "Working: using #{tool_label(conversation.current_tool)}" : "Working"
    when "unknown" then "Checking run status"
    when "stopped" then "Stopped: its computer is off"
    end
  end

  def preview_of(text, empty: nil)
    # A text the app sent, without the note before it: a row has no request id to read it by (Message#incoming).
    text = text.to_s.sub(Message::DOCUMENT_CHANGES, "").then { it[Message::SENT_TEXT, 1] || it }
    if (incoming = Message.new(role: "user", content: text).incoming)
      text = incoming.trusted ? incoming.body : [ incoming.sender, incoming.body ].compact.join(": ")
    elsif (skill = text.match(Message::SKILL_BLOCK))
      text = [ "/skill:#{skill[1]}", skill[4] ].compact.join(" ")
    end
    # Undo the extra escaping of entities without turning them into Markdown syntax.
    text = text.gsub(Message::TOOL_MARKER, "").gsub(/&amp;(?=(?:[a-z][a-z0-9]*|#\d+|#x[0-9a-f]+);)/i, "&")
    plain = Message.plain_text(text.encode(Encoding::UTF_8)) unless text.blank?
    plain&.truncate(140).presence || empty&.truncate(140) || "No messages yet"
  end

  # What keeps the agent list still under the person's hand (sidebar_order_controller).
  # Rows sort by the last news for the person (Conversation::Standing) and change
  # in place at once; a move waits while the pointer, keyboard focus or a scroll
  # is on the list, then comes a second later, and the list moves at most every
  # two seconds. A click that ends on another row than it began on opens nothing.
  def sidebar_order_actions
    %w[ pointerenter->sidebar-order#hold pointerleave->sidebar-order#release focusin->sidebar-order#hold focusout->sidebar-order#release
        scroll->sidebar-order#scrolled pointerdown->sidebar-order#press click->sidebar-order#guard ].join(" ")
  end

  # Holding a row or a workspace's name opens its menu as the phone app's own sheet (native/context_menu_controller):
  # a finger that moves or lifts first is a scroll or a tap; the hold's own click opens nothing.
  def context_menu_hold
    %w[ pointerdown->native--context-menu#press pointermove->native--context-menu#move pointerup->native--context-menu#release
        pointercancel->native--context-menu#release click->native--context-menu#swallow ].join(" ")
  end
end
