# Agent upkeep the operator runs.
#
#   bin/rails agents:use_install_default_model AGENT_ID=8
#   bin/rails agents:create_mailboxes AGENTS=7,8 [CONFIRM=yes]
namespace :agents do
  # Moves one agent onto the install's default model and thinking level
  # (APP__DEFAULT_MODEL, APP__DEFAULT_THINKING_LEVEL), through the agent's own
  # checks: a model this install doesn't offer is refused.
  desc "Move one agent onto the install's default model and thinking level"
  task use_install_default_model: :environment do
    model, thinking_level = DurableAssistants.config(:app, :default_model), DurableAssistants.config(:app, :default_thinking_level)
    abort "Set APP__DEFAULT_MODEL and APP__DEFAULT_THINKING_LEVEL first" unless model && thinking_level
    agent = Agent.find_by(id: ENV["AGENT_ID"]) or abort "AGENT_ID= names the agent" # tenancy-ok: the operator names the one agent
    agent.update!(model:, thinking_level:)
    puts "Agent #{agent.id} runs on #{model} at #{thinking_level}."
  end

  # Makes the mailboxes of agents made before the mail host was set up, each
  # as a new agent's is (Agent::Mailbox), one after another. Says what it
  # would do unless CONFIRM=yes. A mailbox the mail host has already is used
  # only with its login saved as the agent's calendar login; otherwise the
  # agent is skipped, saying why: its password is never read or changed here.
  desc "Make the named agents' own mailboxes (AGENTS=7,8); a dry run unless CONFIRM=yes"
  task create_mailboxes: :environment do
    ids = ENV["AGENTS"].to_s.split(",").map(&:strip).reject(&:empty?)
    abort "AGENTS= names the agents, comma-separated" if ids.empty?
    abort "Set MXROUTE__SERVER, MXROUTE__USERNAME, MXROUTE__API_KEY and MAIL__DOMAIN first" unless Agent::Mailbox.configured?
    write = ENV["CONFIRM"] == "yes"
    Agent.where(id: ids).order(:id).each do |agent| # tenancy-ok: the operator names the agents
      mailbox = Agent::Mailbox.new(agent)
      if agent.own_mailbox?
        puts "Agent #{agent.id}: has a mailbox already, #{agent.caldav_username}"
      elsif write
        mailbox.create
        puts "Agent #{agent.id}: made #{mailbox.address} and its calendar"
      else
        puts "Agent #{agent.id}: would make a mailbox at #{mailbox.address} (CONFIRM=yes makes it)"
      end
    rescue Agent::Mailbox::Error, DurableAssistants::Caldav::Error => error
      puts "Agent #{agent.id}: skipped: #{error.message}"
    end
  end
end
