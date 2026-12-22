# Routines kept as rows before add_routine wrote them to her calendar, moved
# onto each agent's own task list (Routine#move_to_calendar!), each row kept
# and paused once its task is read back. The operator runs it; it counts what
# it would move and refuse unless CONFIRM=1. Moved, kept (to try again) and
# refused (it can't move), with why.
#
#   bin/rails routines:move_to_calendar
#   bin/rails routines:move_to_calendar CONFIRM=1
namespace :routines do
  desc "Move every routine row onto its agent's own task list; a dry run that counts them unless CONFIRM=1"
  task move_to_calendar: :environment do
    failed = 0
    Routine.includes(:agent).order(:agent_id, :id).group_by(&:agent).each do |agent, routines| # tenancy-ok: the operator moves every agent's
      if ENV["CONFIRM"] == "1"
        refused, kept = [], []
        routines.each do |routine|
          routine.move_to_calendar!
        rescue Routine::NotMoved => error
          refused << error.message
        rescue Routine::NotReadBack, DurableAssistants::Caldav::Error => error
          kept << error.message
        end
        why = (refused + kept).uniq
        puts "Agent #{agent.id}: moved #{routines.size - refused.size - kept.size}, kept #{kept.size}, refused #{refused.size}#{": #{why.join("; ")}" if why.any?}"
        failed += refused.size + kept.size
      else
        refusals = routines.filter_map(&:refusal)
        puts "Agent #{agent.id}: #{routines.size} #{"routine".pluralize(routines.size)} (#{routines.count(&:once?)} once, " \
          "#{routines.count(&:paused?)} paused): would move #{routines.size - refusals.size}, refuse #{refusals.size}" \
          "#{": #{refusals.uniq.join("; ")}" if refusals.any?} (CONFIRM=1 moves them)"
      end
    end
    abort "#{failed} #{"routine".pluralize(failed)} did not move" if failed.positive?
  end
end
