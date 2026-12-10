require "fugit"

# How an agent wakes itself later: a repeating event on its own calendar,
# shown free, or a task due once on its own task list, each with a reminder
# at its time, which the clock that reads its alarms fires (Agent::Alarm).
# A routine is a standing instruction, a one-off as much as any: a mail or a
# peer's message must never plant one unseen. The person approves every
# one, never "Always", even where the install approves everything, unless
# the install names its workspace as needing no card for them
# (APP__ROUTINES_UNASKED_WORKSPACES); either way they can change or delete
# it in the agent's calendar. A one-off the owner asked for herself is the one
# exception: her text, or in a self-serve workspace her words typed in the app
# or her mail authenticated as hers, approves the first one of its run, once.
# What the routine later sends still asks as any send does, when it runs.
class Tool::AddRoutine < Tool
  include Tool::Calendar

  DAYS = %w[ SU MO TU WE TH FR SA ].freeze

  description "Have yourself woken with a prompt: on a schedule when the person asks for something regular (a morning " \
    "briefing, a weekly check), or once at a time (\"remind me Thursday at 3\"). Give exactly one of schedule or at. " \
    "The prompt is what you will be sent, so write it to yourself. The person approves it first, " \
    "unless their owner asked for this one-off herself."
  # Exactly one of the two: providers refuse oneOf at a schema's top level, so
  # the descriptions say it and #refusal holds it.
  argument :schedule, :string, required: false, min_length: 1, max_length: 200,
    description: "To repeat: plain words, such as \"every weekday at 8am\" or \"every monday at 9:30\", or cron, in your " \
      "time zone, no more often than every 5 minutes. Not with at."
  argument :at, :string, required: false, max_length: 40, pattern: "^\\d{4}-\\d\\d-\\d\\dT\\d\\d:\\d\\d",
    description: "To run once: a date and time in your time zone, as YYYY-MM-DDTHH:MM (an offset, if given, is kept), " \
      "in the future. Not with schedule."
  argument :title, :string, required: false, max_length: 200,
    description: "A few words for it, as the person sees it on their calendar. Left out, the prompt's start."
  argument :prompt, :string, min_length: 1, max_length: Routine::PROMPT_LIMIT,
    description: "What you will be sent each run. Say what to check and what is worth telling the person: " \
      "a run that finds nothing new should end without a reply, which notifies nobody."
  asks :approval, even_approving_everything: true
  sets_routines

  def asks = owner_asked? ? nil : super

  # A cron as an iCalendar repeat, which a phone shows and the alarm reader
  # expands; a routine row moved to her calendar repeats by it too (Routine#move_to_calendar!).
  def self.repeat_rule(cron)
    freq = !cron.hours ? "HOURLY" : cron.weekdays&.any? { it[1] } ? "MONTHLY" : "DAILY"
    [ "FREQ=#{freq}",
      ("BYMONTH=#{cron.months.join(",")}" if cron.months),
      ("BYMONTHDAY=#{cron.monthdays.join(",")}" if cron.monthdays),
      ("BYDAY=#{cron.weekdays.map { |day, nth| "#{nth}#{DAYS[day]}" }.join(",")}" if cron.weekdays),
      ("BYHOUR=#{cron.hours.join(",")}" if cron.hours),
      "BYMINUTE=#{cron.minutes.join(",")}" ].compact.join(";")
  end

  # It lives on her own list, where her alarms are read.
  def self.available_to?(agent) = agent.alarm_calendar?

  def refusal
    return schedule_refusal if arguments["schedule"].present? && arguments["at"].blank?
    given = arguments.slice("schedule", "at").compact_blank.keys
    return "Give exactly one of schedule (to repeat) or at (once), not #{given.none? ? "neither" : "both"}." unless given.one?
    return unless given == [ "at" ]
    at = arguments["at"]
    time = Routine.local_time(at, agent.time_zone)
    return "I can't read #{at} as a date and time; give one as YYYY-MM-DDTHH:MM." unless time
    "#{at} has already passed: it is now #{Time.current.in_time_zone(time.time_zone).strftime("%Y-%m-%d %H:%M")} in your time zone. " \
      "Give a time in the future." unless time.future?
  end

  # A one-off's card says when, in words, and in which zone; a self-serve owner's on a 12-hour clock, its zone in words.
  def approval_title(arguments)
    time = Routine.local_time(arguments["at"], agent.time_zone) if arguments["schedule"].blank?
    return unless time
    if agent.workspace.self_serve?
      "Do this once, #{Routine.in_words(time, twelve_hour: true)} #{zone_words}?"
    else
      "Wake #{agent.name} once, #{Routine.in_words(time)} #{Routine.zone_in_words(time)}?"
    end
  end

  alias self_serve_title approval_title

  # A one-off's card waits until its time and no longer: past it there is nothing left to say yes to.
  def expires_in
    time = once_at or return
    [ time - Time.current, Invocation::WAIT.to_i ].min.seconds
  end

  # A one-off's card that waited past its time, as it last reads.
  def missed
    time = once_at or return
    "This was for #{time.strftime("%-l:%M %P %a %-d %b")}. That time has passed, so #{agent.name} didn’t do it."
  end

  # A self-serve owner's one-off: its alarm fires once (Agent::Alarm.occurrences, a task with no repeat).
  def approval_note(arguments)
    return if arguments["at"].blank?
    return "In #{agent.name}’s time zone, #{zone_words}. It happens once." if agent.workspace.self_serve?
    "In #{agent.name}'s time zone, #{agent.time_zone}. It runs once, then is gone."
  end

  # A self-serve owner's one-off card: what she will be sent, in her own words, without the machine time the title says.
  def details(arguments)
    return unless agent.workspace.self_serve? && arguments["at"].present?
    arguments.except("at", "schedule", "prompt", Tool::NOTE).merge("What she’ll do" => arguments["prompt"])
  end

  def call(prompt:, title: nil, schedule: nil, at: nil)
    list = own_list(at ? "tasks" : "events") or raise Refusal, "You have no #{at ? "task list" : "calendar"} of your own to keep it on."
    first = at ? Routine.local_time(at, agent.time_zone) : cron(schedule).next_time.to_t.in_time_zone(zone)
    raise Refusal, "#{Routine.in_words(first)} has passed; give a time in the future." unless first.future?
    calendar, item, _, id = editing(list, nil, at ? :task : :event)
    item.summary = title.presence || prompt.squish.truncate(80)
    item.description = prompt
    if at
      item.due = stored(first, calendar)
    else
      item.dtstart = stored(first, calendar)
      item.rrule = [ self.class.repeat_rule(cron(schedule)) ]
      item.transp = "TRANSPARENT"
    end
    alarm!(item, 0, related: ("END" if at))
    save(list, id, calendar, item, nil)
    { list: list, id: id, schedule: at ? "once, #{Routine.in_words(first)}" : schedule, nextRun: first.iso8601,
      change: "To change it use #{at ? "calendar_save_task" : "calendar_save_event"}, and to cancel it calendar_delete, with this list and id." }
  end

  private
    # The first one-off since the owner's own message that started the run
    # (Conversation#owners_message): what a page or mail read since asks for,
    # a second one or a repeating one, gets a card.
    def owner_asked?
      return false if arguments["at"].blank?
      asked = conversation.owners_message(before: invocation.created_at) or return false
      conversation.invocations.where(tool_name: self.class.tool_name, created_at: asked.created_at..).order(:id).first == invocation
    end

    def caldav = @caldav ||= agent.own_caldav

    def once_at = (Routine.local_time(arguments["at"], agent.time_zone) if arguments["schedule"].blank?)

    # Her zone as people say it: "Pacific time".
    def zone_words = PhoneNumberOrder::Place.zone_words(ActiveSupport::TimeZone[agent.time_zone].tzinfo.name)

    # A one-off is a task, a routine an event: on her own list that takes it.
    def own_list(kind)
      caldav.lists.find { it[:own] && it[:kinds].include?(kind) }&.dig(:list)
    rescue DurableAssistants::Caldav::Error => error
      raise Refusal, "#{error.message} Nothing was changed."
    end

    # In her own time zone: "8am" is 8am where she is.
    def cron(schedule)
      parsed = Fugit.parse_cronish(schedule.to_s)
      parsed && Fugit::Cron.parse("#{parsed.to_cron_s} #{zone.tzinfo.name}")
    end

    def schedule_refusal
      cron = cron(arguments["schedule"])
      return "#{arguments["schedule"]} isn't a schedule I can read; try \"every weekday at 8am\" or \"every monday at 9:30\"." unless cron
      return "Give days of the month or days of the week, not both." if cron.monthdays && cron.weekdays
      first = cron.next_time.to_t
      "#{arguments["schedule"]} runs more often than every #{Routine::SHORTEST_GAP.inspect}." if cron.next_time(first).to_t - first < Routine::SHORTEST_GAP
    end
end
