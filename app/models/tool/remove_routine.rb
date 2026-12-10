class Tool::RemoveRoutine < Tool
  description "Stop one of your older routines for good, by its id from list_routines. One add_routine made is on your calendar: " \
    "cancel it with calendar_delete, by the list and id add_routine gave. The person approves it first."
  argument :id, :integer, minimum: 1
  asks :approval
  changes_itself
  sets_routines

  def call(id:)
    agent.routines.find(id).destroy!
    { removed: id }
  end
end
