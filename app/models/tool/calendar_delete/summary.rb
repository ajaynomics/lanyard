# Builds the CalDAV preview hash for Tool::CalendarDelete so the approval card
# shows the item's title, date/due, list display name, repeat rule and first note line.
class Tool::CalendarDelete::Summary
  FALLBACK_TITLE = "Delete this calendar item?".freeze
  UNAVAILABLE_MESSAGE = "Couldn’t read this calendar item, so its details aren’t shown.".freeze

  def initialize(tool)
    @tool = tool
  end

  def preview
    list = @tool.arguments["list"].to_s
    id = @tool.arguments["id"].to_s
    return unavailable unless list.present? && id.present? && @tool.agent.calendar?
    return unavailable unless list.match?(DurableAssistants::Caldav::SEGMENT) && id.match?(DurableAssistants::Caldav::SEGMENT)

    _, calendar = @tool.send(:caldav).item(list, id)
    if (event = calendar.events.find { it.recurrence_id.nil? })
      event_preview(event, list)
    elsif (task = calendar.todos.find { it.recurrence_id.nil? })
      task_preview(task, list)
    else
      unavailable
    end
  rescue DurableAssistants::Caldav::Unlisted, DurableAssistants::Caldav::NotFound
    unavailable
  rescue DurableAssistants::Caldav::Error => error
    Rails.error.report(error, handled: true, context: { agent_id: @tool.agent.id, tool: "calendar_delete" })
    unavailable
  end

  private
    def unavailable
      Tool::DeletePreview.unavailable(title: FALLBACK_TITLE, message: UNAVAILABLE_MESSAGE)
    end

    def list_display_name(list)
      @tool.send(:caldav).lists.find { it[:list] == list }&.dig(:name).to_s.squish.presence
    rescue DurableAssistants::Caldav::Error => error
      Rails.error.report(RuntimeError.new("Calendar list lookup failed (#{error.class.name})"), handled: true, context: { agent_id: @tool.agent.id })
      nil
    end

    def event_preview(event, list)
      title = event.summary.to_s.squish.presence
      own = @tool.send(:own_address)
      guests = own.present? && CalendarInvite.organised_by?(event, own) ? event.attendee.map { CalendarInvite.mailbox(it) }.uniq - [ own ] : []
      card_title = if guests.any?
        Tool::DeletePreview.quoted("Delete", title, fallback: "Delete this event", suffix: " and email a cancellation to #{guests.to_sentence}?")
      else
        Tool::DeletePreview.quoted("Delete", title, fallback: "Delete this event")
      end

      Tool::DeletePreview.found(
        title: card_title,
        fields: {
          "Title" => title,
          "When" => Tool::DeletePreview.format_when(event.dtstart, event.dtend, @tool.send(:zone)),
          "Calendar" => list_display_name(list),
          "Repeats" => Tool::DeletePreview.repeat_in_words(event.rrule.first),
          "Notes" => Tool::DeletePreview.first_line(event.description)
        },
        guests: guests
      )
    end

    def task_preview(task, list)
      title = task.summary.to_s.squish.presence
      Tool::DeletePreview.found(
        title: Tool::DeletePreview.quoted("Delete", title, fallback: "Delete this task"),
        fields: {
          "Title" => title,
          "Due" => Tool::DeletePreview.format_due(task.due, @tool.send(:zone)),
          "List" => list_display_name(list),
          "Repeats" => Tool::DeletePreview.repeat_in_words(task.rrule.first),
          "Notes" => Tool::DeletePreview.first_line(task.description)
        }
      )
    end
end
