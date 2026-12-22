# Her calendar on home's card (Agents::CalendarsController): her next three
# events and her open reminders, read from her own CalDAV account
# (Agent#own_caldav), never written. No account is nil, and home says she has
# none set up yet; a server that doesn't answer raises so home says it didn't
# load. What she has is kept a few minutes, so the card asks her server once in a while.
class Agent::Agenda
  EVENTS = 3
  REMINDERS = 5
  AHEAD = 60.days
  KEPT = 5.minutes
  # The whole read, well under kamal-proxy's response_timeout (120 s): past it, home says it didn't load.
  DEADLINE = 10.seconds
  LATE = :late
  class Late < StandardError; end

  def self.deadline = DEADLINE

  # An event or a reminder as home shows it: its title and when, a Date for a whole day.
  Item = Data.define(:title, :at) do
    def when = at.is_a?(Date) ? at.strftime("%a, %b %-d") : at&.strftime("%a, %b %-d, %-l:%M %p")
  end

  attr_reader :events, :reminders, :missed_lists

  # Late when every list missed, saying which.
  class AllMissed < Late
    attr_reader :missed

    def initialize(missed)
      @missed = missed
      super("execution expired")
    end
  end

  def self.read(agent, deadline: self.deadline)
    result = Rails.cache.fetch([ agent, :agenda, 2 ], expires_in: KEPT, skip_nil: true) do
      caldav = agent.own_caldav
      next unless caldav

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      begin
        bounded = caldav.within(deadline)
        lists = Rails.cache.fetch([ agent, :agenda_lists ], expires_in: KEPT) { bounded.lists }
        agenda = new(bounded, ActiveSupport::TimeZone[agent.time_zone] || Time.zone, lists:)
        report_late(agent, started, agenda.missed) if agenda.missed_lists.positive?
        agenda
      rescue AllMissed => late
        report_late(agent, started, late.missed)
        LATE
      rescue Late, DurableAssistants::Caldav::Late
        report_late(agent, started, [])
        LATE
      end
    end
    raise Late, "execution expired" if result == LATE

    result
  end

  # How long the read took and which lists missed it, each as a digest of its
  # id: a list's id can be a name she chose, so none is sent as it is.
  def self.report_late(agent, started, missed)
    error = Late.new
    Rails.logger.warn "Her calendar didn't load: #{error.class}"
    elapsed_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
    lists = missed.map { Digest::SHA256.hexdigest(it.to_s).first(10) }.sort
    Rails.error.report(RuntimeError.new("Agent calendar card failed (#{error.class.name})"), handled: true,
      context: { agent_id: agent.id, elapsed_ms:, missed: missed.size, lists: })
  end

  # Every list is read at once, each to the one deadline: read one after
  # another, a slow list used up the time of every list after it (GlitchTip #2420).
  def initialize(caldav, zone, lists: caldav.lists)
    @caldav, @zone, @now = caldav, zone, Time.current.in_time_zone(zone)
    from, to = @now - Tool::CalendarFind::SLACK, @now + AHEAD
    reads = lists.select { it[:kinds].include?("events") }.map { |list| [ :events, list[:list], -> { @caldav.items(list[:list], "events", from:, to:).flat_map { |_, _, calendar| calendar.events } } ] } +
      lists.select { it[:kinds].include?("tasks") }.map { |list| [ :tasks, list[:list], -> { @caldav.items(list[:list], "tasks", incomplete: true).flat_map { |_, _, calendar| calendar.todos } } ] }
    read = read_at_once(reads)
    @missed = read.filter_map { |_, name, items| name unless items }.uniq
    raise AllMissed.new(@missed) if reads.any? && read.none? { |_, _, items| items }
    @events = upcoming(read.select { it.first == :events }.flat_map { it.last || [] }).sort_by { start_of(it.at) }.first(EVENTS)
    @reminders = open_reminders(read.select { it.first == :tasks }.flat_map { it.last || [] }).sort_by { it.at ? start_of(it.at) : @now + 100.years }.first(REMINDERS)
    @missed_lists = @missed.size
  end

  # Which lists missed the deadline; not kept in the cache.
  attr_reader :missed

  # Kept in the cache as home shows it, never with her login.
  def marshal_dump = [ events, reminders, missed_lists ]

  def marshal_load(kept)
    @events, @reminders, @missed_lists = kept
  end

  private
    # The server expands a repeating event into its occurrences in the range;
    # what has already started, or a day already past, is left out here.
    def upcoming(events)
      events.filter_map do |event|
        at = moment(event.dtstart)
        Item.new(event.summary.to_s, at) if at && (at.is_a?(Date) ? at >= @now.to_date : at >= @now)
      end
    end

    def open_reminders(todos)
      todos.reject { it.status.to_s.upcase.in?(Agent::Alarm::SETTLED) }
        .map { Item.new(it.summary.to_s, moment(it.due)) }
    end

    # [kind, list, items], items nil for a list that missed the deadline. Each
    # read is bounded by the client's deadline (DurableAssistants::Caldav#within),
    # so every thread ends by then. Any other error is raised here, as before.
    def read_at_once(reads)
      threads = reads.map do |kind, name, read|
        Thread.new do
          Thread.current.report_on_exception = false
          Rails.application.executor.wrap do
            [ kind, name, read.call ]
          rescue Late, DurableAssistants::Caldav::Late
            [ kind, name, nil ]
          end
        end
      end
      ActiveSupport::Dependencies.interlock.permit_concurrent_loads { threads.map(&:value) }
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
