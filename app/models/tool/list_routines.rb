class Tool::ListRoutines < Tool
  description "List your older routines, kept before add_routine put them on your calendar: the prompts you are sent, " \
    "and when each runs next. Ones add_routine made are on your calendar instead: find them with calendar_find."
  def call
    { routines: agent.routines.order(:id).map { |routine|
      { id: routine.id, schedule: routine.in_words, prompt: routine.prompt, paused: routine.paused?,
        nextRun: routine.next_run_at&.in_time_zone(agent.time_zone)&.iso8601 } } }
  end
end
