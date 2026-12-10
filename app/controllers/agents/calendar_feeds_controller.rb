module Agents
  # A new link to her read-only calendar feed, for the workspace's owner
  # alone: the old one stops at once (CalendarFeedsController).
  class CalendarFeedsController < ApplicationController
    include AgentSettings

    before_action { head :not_found unless @agent.owned_by?(Current.user) }

    def update
      @agent.regenerate_calendar_feed_token
      saved agent_section_path(@agent, :channels)
    end
  end
end
