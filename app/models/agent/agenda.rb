# Her calendar on home's card (Agents::CalendarsController): her next three
# events and her open reminders, read from her own CalDAV account
# (Agent#own_caldav), never written. No account, or a server that doesn't
# answer, is nil, and home says she has no calendar set up yet. What she has
# is kept a few minutes, so the card asks her server once in a while.
class Agent::Agenda
  EVENTS = 3
  REMINDERS = 5
  AHEAD = 60.days
  KEPT = 5.minutes

  # An event or a reminder as home shows it: its title and when, a Date for a whole day.
  Item = Data.define(:title, :at) do
    def when = at.is_a?(Date) ? at.strftime("%a, %b %-d") : at&.strftime("%a, %b %-d, %-l:%M %p")
  end

  attr_reader :events, :reminders

  def self.read(agent)
    Rails.cache.fetch([ agent, :agenda ], expires_in: KEPT, skip_nil: true) do
      caldav = agent.own_caldav
      new(caldav, ActiveSupport::TimeZone[agent.time_zone] || Time.zone) if caldav
    end
  rescue DurableAssistants::Caldav::Error
    nil
  end

  def initialize(caldav, zone)
    @caldav, @zone, @now = caldav, zone, Time.current.in_time_zone(zone)
    lists = caldav.lists
    @events = upcoming(lists.select { it[:kinds].include?("events") }).sort_by { start_of(it.at) }.first(EVENTS)
    @reminders = open_reminders(lists.select { it[:kinds].include?("tasks") }).sort_by { it.at ? start_of(it.at) : @now + 100.years }.first(REMINDERS)
  end

  # Kept in the cache as home shows it, never with her login.
  def marshal_dump = [ events, reminders ]

  def marshal_load(kept)
    @events, @reminders = kept
  end

  private
    # The server expands a repeating event into its occurrences in the range;
    # what has already started, or a day already past, is left out here.
    def upcoming(lists)
      lists.flat_map do |list|
        @caldav.items(list[:list], "events", from: @now - Tool::CalendarFind::SLACK, to: @now + AHEAD).flat_map { |_, _, calendar| calendar.events }
      end.filter_map do |event|
        at = moment(event.dtstart)
        Item.new(event.summary.to_s, at) if at && (at.is_a?(Date) ? at >= @now.to_date : at >= @now)
      end
    end

    def open_reminders(lists)
      lists.flat_map { @caldav.items(it[:list], "tasks").flat_map { |_, _, calendar| calendar.todos } }
        .reject { it.status.to_s.upcase.in?(Agent::Alarm::SETTLED) }
        .map { Item.new(it.summary.to_s, moment(it.due)) }
    end

    def moment(value)
      value = value.value if value.respond_to?(:value)
      case value
      when DateTime, Time then value.in_time_zone(@zone)
      when Date then value
      end
    end

    def start_of(at) = at.is_a?(Date) ? at.in_time_zone(@zone) : at
end
