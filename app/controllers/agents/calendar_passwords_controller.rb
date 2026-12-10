module Agents
  # Her mailbox's password, which is her calendar's, shown once to the
  # workspace's owner to add her calendar to a phone (docs/calendar.md,
  # "On a phone"). Asked for by a POST, so a link preview or a reload never
  # shows it; after that once, never again. For anyone else, nothing is here.
  class CalendarPasswordsController < ApplicationController
    include AgentSettings

    # Not for a self-serve owner, whose phone takes the read-only feed alone.
    before_action { head :not_found unless @agent.owned_by?(Current.user) && @agent.own_mailbox? && !@agent.workspace.self_serve? }

    def create
      response.set_header("Cache-Control", "no-store")
      @password = @agent.reveal_caldav_password
    end
  end
end
