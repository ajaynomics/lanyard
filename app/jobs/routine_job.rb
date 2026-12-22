# Every minute (config/recurring.yml), deliberately global: each routine that
# is due, whoever owns it, runs unless its agent is busy or the person wrote
# to it within Routine::QUIET, and then runs on a later minute, once.
class RoutineJob < ApplicationJob
  limits_concurrency key: "routines"

  def perform
    Routine.due.includes(agent: :conversation).find_each do |routine| # tenancy-ok: the clock wakes every owner's agents
      # Waiting on the person, or a run Rails can't vouch for yet, counts as busy too.
      next if routine.agent.conversation.status.in?(%w[ running waiting unknown ])
      next if routine.interrupts?
      PollingOutage.new("routine/#{routine.id}").ride_out([ DurableAssistants::PiDurable::Client::Error ]) do
        routine.run
      end
    rescue Conversation::Mismatch, Conversation::Submission::Refused => problem
      # One agent that cannot be reached must not hold up the rest; report at once.
      Rails.logger.warn("Routine #{routine.id} not run: #{problem.class.name}")
      Rails.error.report(problem, handled: true, context: { routine_id: routine.id, agent_id: routine.agent_id })
    end
  end
end
