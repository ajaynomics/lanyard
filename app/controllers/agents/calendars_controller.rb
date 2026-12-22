module Agents
  # Her calendar on home's card (home/_card), filled into its frame once the
  # card is shown: what Agent::Agenda reads, or that she has none set up. A
  # read that fails (CalDAV down or otherwise) is reported and says it didn't
  # load, rather than leaving the frame to Turbo's "Content missing"; the log
  # names only its class.
  class CalendarsController < ApplicationController
    def show
      @agent = find_in_workspace(:agents, params[:agent_id])
      @agenda = begin
        Agent::Agenda.read(@agent)
      rescue Agent::Agenda::Late
        @failed = true
        nil
      rescue StandardError => error
        logger.warn "Her calendar didn't load: #{error.class}"
        Rails.error.report(RuntimeError.new("Agent calendar card failed (#{error.class.name})"), handled: true, context: { agent_id: @agent.id })
        @failed = true
        nil
      end
    end
  end
end
