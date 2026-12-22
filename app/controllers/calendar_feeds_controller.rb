# An agent's calendar for a phone to subscribe to, read only, at
# webcal://APP/calendars/TOKEN.ics (docs/calendar.md, "On a phone"). The
# link's token is the whole claim, so no sign-in; any other token is 404, and
# its owner can reset it (Agents::CalendarFeedsController). Rate limited
# (docs/open-routes.md).
#
# Her events for the next 60 days, and each open reminder due at a time as a
# short event, since a phone ignores a reminder in a feed. Read from her own
# calendar each time; with it unreachable, an empty calendar, not an error.
class CalendarFeedsController < ActionController::API
  rate_limit to: 60, within: 1.minute, name: "address"

  DAYS = 60
  REMINDER = 15.minutes

  def show
    agent = Agent.find_by(calendar_feed_token: params[:token].to_s) if params[:token].to_s.length >= 24 # tenancy-ok: the token names one agent
    return head :not_found unless agent

    response.set_header("Cache-Control", "private, max-age=300")
    render plain: feed(agent.own_caldav, agent_id: agent.id).to_ical, content_type: "text/calendar"
  end

  private
    def feed(caldav, agent_id:)
      Icalendar::Calendar.new.tap do |calendar|
        lists = caldav ? caldav.lists.select { it[:own] } : []
        lists.each do |list|
          events(caldav, list[:list]).each { calendar.add_event(it) } if list[:kinds].include?("events")
          reminders(caldav, list[:list]).each { calendar.add_event(it) } if list[:kinds].include?("tasks")
        end
      rescue DurableAssistants::Caldav::Error => error
        Rails.error.report(RuntimeError.new("Calendar feed read failed (#{error.class.name})"), handled: true, context: { agent_id: agent_id })
        calendar.events.clear
      end
    end

    def events(caldav, list)
      caldav.items(list, "events", from: Time.current, to: DAYS.days.from_now).flat_map { |_, _, calendar| calendar.events }
    end

    def reminders(caldav, list)
      todos = caldav.items(list, "tasks").flat_map { |_, _, calendar| calendar.todos }
      todos.select { it.due && it.status.to_s.upcase.in?([ "", "NEEDS-ACTION", "IN-PROCESS" ]) }.map do |todo|
        Icalendar::Event.new.tap do |event|
          event.uid = "#{todo.uid}-reminder"
          event.summary = "Reminder: #{todo.summary}"
          if todo.due.is_a?(Icalendar::Values::Date)
            event.dtstart = Icalendar::Values::Date.new(todo.due.value)
          else
            event.dtstart = Icalendar::Values::DateTime.new(todo.due.value.utc, "tzid" => "UTC")
            event.dtend = Icalendar::Values::DateTime.new(todo.due.value.utc + REMINDER, "tzid" => "UTC")
          end
        end
      end
    end
end
