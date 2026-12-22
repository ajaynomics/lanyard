class Tool::RemoveRoutine < Tool
  include Tool::DeletePreview

  TITLE = "Stop this reminder?".freeze

  description "Stop one of your older routines for good, by its id from list_routines. One add_routine made is on your calendar: " \
    "cancel it with calendar_delete, by the list and id add_routine gave. The person approves it first."
  argument :id, :integer, minimum: 1
  asks :approval
  changes_itself
  sets_routines

  def approval_title(_arguments) = TITLE
  def self_serve_title(_arguments) = TITLE

  def preview
    routine = agent.routines.find_by(id: arguments["id"]) if arguments["id"].present?
    unless routine
      return Tool::DeletePreview.unavailable(title: TITLE, message: "Couldn’t read this reminder, so its details aren’t shown.")
    end

    zone = ActiveSupport::TimeZone[agent.time_zone] || ActiveSupport::TimeZone["UTC"]
    schedule = routine.once? ? Routine.in_words(routine.once_at.in_time_zone(zone)) : routine.schedule
    Tool::DeletePreview.found(title: TITLE, fields: { "Schedule" => schedule, "What it does" => Tool::DeletePreview.first_line(routine.prompt) })
  end

  def call(id:)
    agent.routines.find(id).destroy!
    { removed: id }
  end
end
