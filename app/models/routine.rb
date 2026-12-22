require "fugit"

# Something that wakes an agent: a prompt sent to its thread on a schedule,
# written as Solid Queue writes one ("every weekday at 8am", or cron), in the
# agent's time zone, or once at a time (`once_at`, "Thursday at 3"), after
# which it is gone. The agent sets its routines when asked (Tool::AddRoutine);
# the person sees, pauses and deletes them on its page. RoutineJob delivers
# them: never while the agent is busy, and a run missed while it was busy or
# the app was down happens once, not once per miss.
class Routine < ApplicationRecord
  encrypts_content :prompt

  # The most often a routine may run: each run costs a model turn.
  SHORTEST_GAP = 5.minutes
  # A routine waits while the person is talking with the agent: until this
  # long after they last wrote in its thread, it stays due (RoutineJob).
  QUIET = 15.minutes
  PROMPT_LIMIT = 4_000
  # How each run ends: a run with nothing for the person says nothing, and a
  # run that says nothing notifies nobody (Conversation::Notifiable#notify_reply).
  SILENCE = "Do what it asks; nobody is waiting for a reply. If nothing in it needs the person, end without one.".freeze

  belongs_to :agent
  broadcasts_refreshes_to :agent

  scope :active, -> { where(paused_at: nil) }
  scope :due, -> { active.where(next_run_at: ..Time.current) }

  validates :prompt, presence: true, length: { maximum: PROMPT_LIMIT }
  validate :schedule_is_readable, unless: :once?
  validate :once_is_ahead, if: -> { once? && once_at_changed? }
  before_validation :pin, if: :once?
  before_save :plan, if: -> { schedule_changed? || once_at_changed? || paused_at_changed? }

  # A time as the agent writes it: "2026-11-19T15:00" is 3pm in its zone; an
  # offset, if given, is kept. nil for one it can't read, 30 February among them.
  def self.local_time(text, zone)
    return unless text.to_s.match?(/\A\d{4}-\d\d-\d\dT\d\d:\d\d/)
    DateTime.iso8601(text)
    (ActiveSupport::TimeZone[zone] || ActiveSupport::TimeZone["UTC"]).iso8601(text)
  rescue ArgumentError
    nil
  end

  # On a 12-hour clock ("3:00 pm") for a self-serve owner, who reads the approved words.
  def self.in_words(time, twelve_hour: false)
    clock = twelve_hour ? "%-l:%M %P" : "%H:%M"
    time.strftime(time.year == Time.current.in_time_zone(time.time_zone).year ? "%a %-d %b at #{clock}" : "%a %-d %b %Y at #{clock}")
  end

  def paused? = paused_at.present?
  def once? = once_at.present?

  # How the person and the agent read it: its schedule, or its one time.
  def in_words = once? ? "once, #{self.class.in_words(once_at.in_time_zone(zone))}" : schedule

  # The agent's thread gets the prompt, from its schedule; the next run is
  # the first after now, so however many were missed this is the one. Its
  # agent paused, one run waits among the held messages, however many come due.
  # A one-off has had its run then, held or not, and goes.
  def run
    deliver unless waiting?
    once? ? destroy! : update!(next_run_at: next_time)
  end

  # Its run due at `due`, stopped while its agent had no plan, once more now
  # (Conversation#deliver_held_for_plan), saying when it was due, as a late
  # run does (#lateness). Under its own id, so it is sent once however often asked.
  def deliver_late(due)
    send_run(", due #{self.class.in_words(due.in_time_zone(zone))}", request_id: "routine:#{id}:#{due.to_i}:late")
  end

  # The routine of `agent`'s and the time its run sent as `request_id` was
  # due (#deliver), or nil: one since gone, as a one-off is once run, or an
  # id of any other form.
  def self.stopped_run(agent, request_id)
    id, due = run_of(request_id)
    routine = id && agent.routines.find_by(id:) or return
    [ routine, Time.zone.at(due) ]
  end

  def self.run_of(request_id) = request_id.to_s.match(/\Aroutine:(\d+):(\d+)\z/)&.captures&.map(&:to_i)
  private_class_method :run_of

  def waiting? = agent.conversation.held.exists?([ "request_id LIKE ?", "routine:#{id}:%" ])

  # The person wrote in the agent's thread within QUIET: the routine would cut in.
  def interrupts? = agent.conversation.messages.where(role: "user").where("messages.created_at > ?", QUIET.ago).any?(&:from_person?)

  def next_time(after = Time.current) = once? ? once_at : cron&.next_time(after)&.to_t

  # Why a row stays a row rather than moving to her calendar (#move_to_calendar!).
  class NotMoved < StandardError; end
  # A task written that could not be read back: the row stays as it was, and the next run finds it.
  class NotReadBack < StandardError; end

  # Onto her own task list (bin/rails routines:move_to_calendar), through her
  # own calendar login, as add_routine writes a one-off: a task due at its
  # next run, repeating as its schedule does, with an alarm then; paused, an
  # alarm that never fires. It carries her owner's mark, as hers. No row is
  # deleted: once the server has the task, read back, the row is paused, so
  # RoutineJob never fires it as well as her alarm. Until then RoutineJob goes on running it.
  def move_to_calendar!
    raise NotMoved, refusal if refusal
    caldav = agent.alarm_caldav
    list = caldav.lists.find { it[:own] && it[:kinds].include?("tasks") }&.dig(:list) or raise NotMoved, "no task list of her own"
    write_task(caldav, list)
    raise NotReadBack, "its task was written but not read back" unless written?(caldav, list)
    update!(paused_at: Time.current) unless paused?
  end

  # Why it can't move, as far as the row and its agent's settings say, without asking her calendar; nil when it can.
  def refusal
    # Past its one time, the alarm clock would never read it back: RoutineJob, which runs a missed one late, keeps it.
    if once? && once_at.past? then "its time has passed; RoutineJob runs it"
    elsif !agent.alarm_caldav then "no calendar of her own"
    end
  end

  # "8am" moves with the agent's time zone; a one-off's instant does not.
  def replan = update!(next_run_at: paused? ? nil : next_time)

  private
    # Named for the row, so a write that landed with no answer is found on the next run, never made twice:
    # the server refuses a second new item at its name (If-None-Match).
    def write_task(caldav, list)
      caldav.put(list, "routine-#{id}", as_task)
    rescue DurableAssistants::Caldav::Error => error
      raise unless error.status == 412 && written?(caldav, list)
    end

    def written?(caldav, list) = caldav.item(list, "routine-#{id}").last.todos.any? { it.uid.to_s == task_uid }

    def task_uid = "routine-#{id}@durable-assistants"

    def as_task
      due = (once? ? once_at : next_run_at || next_time).in_time_zone(zone)
      Icalendar::Calendar.new.tap do |calendar|
        calendar.prodid = "-//durable-assistants//EN"
        calendar.add_timezone(zone.tzinfo.ical_timezone(due))
        calendar.todo do |task|
          task.uid = task_uid
          task.dtstamp = Icalendar::Values::DateTime.new(Time.current.utc.strftime("%Y%m%dT%H%M%SZ"))
          task.summary = prompt.squish.truncate(80)
          task.description = prompt
          task.due = Icalendar::Values::DateTime.new(due.strftime("%Y%m%dT%H%M%S"), "tzid" => zone.tzinfo.name)
          task.rrule = [ Tool::AddRoutine.repeat_rule(cron) ] unless once?
          task.alarm { paused? ? silent!(it) : at_due!(it, task) }
          # Set before add_routine, it counts as one she set herself (Agent::OwnersReminder): a routine she made is hers, whenever it moves.
          Agent::OwnersReminder.seal!(agent, task)
        end
      end
    end

    # As Tool::Calendar#alarm! writes them: at the due time, or never (ACTION:NONE, RFC 9074).
    def at_due!(alarm, task)
      alarm.action = "DISPLAY"
      alarm.description = task.summary.to_s
      alarm.trigger = Icalendar::Values::Duration.new("-PT0M", { "related" => "END" })
    end

    def silent!(alarm)
      alarm.action = "NONE"
      alarm.trigger = Icalendar::Values::DateTime.new(Tool::Calendar::NEVER)
    end

    def deliver
      request_id = "routine:#{id}:#{next_run_at.to_i}"
      send_run(lateness(request_id), request_id:)
      self.last_run_at = Time.current
    end

    def send_run(lateness, request_id:)
      agent.conversation.receive(prompt, from: "your schedule (#{in_words}#{lateness})", via: "Routine", trusted: true,
        answer: SILENCE, request_id:, when_busy: "followUp", quiet_ok: true)
    end

    # A run held up by a busy agent or a stopped app says when it was due, so
    # a morning briefing that arrives at 3pm is read as late, not as now.
    # Measured from its first try: a retry under the same id says what that
    # one said, so it is the same send (Conversation::Submission.prepare),
    # not one refused as different that leaves the routine due for good.
    def lateness(request_id)
      tried = agent.conversation.submissions.find_by(request_id:)&.created_at || Time.current
      ", due #{self.class.in_words(next_run_at.in_time_zone(zone))}" if next_run_at < tried - SHORTEST_GAP
    end

    def zone = ActiveSupport::TimeZone[agent.time_zone] || ActiveSupport::TimeZone["UTC"]

    # In the agent's own time zone: "8am" is 8am where it is.
    def cron
      parsed = Fugit.parse_cronish(schedule.to_s)
      parsed && Fugit::Cron.parse("#{parsed.to_cron_s} #{zone.tzinfo.name}")
    end

    # Code from before one-offs reads only the schedule: as cron of the one
    # time's minute, hour, day and month it runs the one-off at that minute.
    def pin
      self.schedule = once_at.in_time_zone(zone).strftime("%-M %-H %-d %-m *")
    end

    def plan
      self.next_run_at = paused? ? nil : next_time
    end

    def schedule_is_readable
      first = next_time
      return errors.add(:schedule, "isn’t one I can read; try “every weekday at 8am” or “every monday at 9:30”") unless first
      errors.add(:schedule, "runs more often than every #{SHORTEST_GAP.inspect}") if next_time(first) - first < SHORTEST_GAP
    end

    def once_is_ahead
      errors.add(:base, "#{self.class.in_words(once_at.in_time_zone(zone))} has passed; give a time in the future") unless once_at.future?
    end
end
