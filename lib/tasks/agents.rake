# Agent upkeep the operator runs.
#
#   bin/rails agents:use_install_default_model AGENT_ID=8
#   bin/rails agents:create_mailboxes AGENTS=7,8 [CONFIRM=yes]
#   bin/rails agents:append_playbook [DRY_RUN=1] [EXCEPT_USER_IDS=3,4] [EXCEPT_AGENT_IDS=7]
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
    failed = 0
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
      failed += 1
      puts "Agent #{agent.id}: skipped: #{error.message}"
    end
    abort "#{failed} #{"agent".pluralize(failed)} skipped" if failed.positive?
  end

  # Adds the starter's playbook (Agent.playbook) to the end of each agent's
  # instructions that lack it, through the agent's own save, so it is kept as
  # a revision. Nothing is removed or rewritten; an agent that has it is
  # skipped. DRY_RUN=1 writes nothing. EXCEPT_USER_IDS skips the agents of
  # those people, EXCEPT_AGENT_IDS those agents. Prints counts and agent ids,
  # never instructions.
  desc "Add the starter's playbook to every agent's instructions that lack it; DRY_RUN=1 writes nothing"
  task append_playbook: :environment do
    playbook = Agent.playbook or abort "The starter's instructions.md has no playbook between its markers"
    dry = ENV["DRY_RUN"] == "1"
    ids = ->(name) { ENV[name].to_s.split(",").map(&:strip).reject(&:empty?).map(&:to_i) }
    except_users, except_agents = ids.("EXCEPT_USER_IDS"), ids.("EXCEPT_AGENT_IDS")
    touched, excluded, had = [], [], []
    Agent.order(:id).find_each do |agent| # tenancy-ok: the operator's upkeep of every agent on the install
      if except_agents.include?(agent.id) || except_users.include?(agent.user_id) then excluded << agent.id
      elsif agent.instructions.include?(Agent::PLAYBOOK_START) then had << agent.id
      else
        agent.update!(instructions: "#{agent.instructions}\n\n#{playbook}") unless dry
        touched << agent.id
      end
    end
    puts "#{dry ? "Would append" : "Appended"} to #{touched.size} agents: #{touched.join(", ")}"
    puts "Skipped #{excluded.size} excluded: #{excluded.join(", ")}"
    puts "Skipped #{had.size} that have it: #{had.join(", ")}"
  end
end
