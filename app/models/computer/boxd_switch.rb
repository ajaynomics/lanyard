# Switches explicitly named agents' computers from Sprites to boxd
# (`bin/rails computers:switch_to_boxd`). Validates every target upfront so a
# bad id or missing setting leaves every record untouched, is safe to run
# again on agents already switched to boxd, and never deletes anything on Sprites
# or boxd (changing provider enqueues ComputerStopJob alone, keeping files).
class Computer::BoxdSwitch
  class Refused < StandardError; end

  def initialize(agent_ids, dry_run: false)
    @agent_ids = Array(agent_ids).map { parse_id(it) }.uniq
    @dry_run = dry_run == true
  end

  def call
    raise Refused, "pass at least one agent id" if @agent_ids.empty?
    raise Refused, "PI_DURABLE__COMPUTERS does not include boxd" unless Computer.providers.include?("boxd")

    agents = load_agents
    to_switch, already_boxd = agents.partition { it.computer.sprites? }

    unless @dry_run
      Computer.transaction do
        to_switch.each { it.computer.update!(provider: "boxd", sprite_service: nil) }
      end
    end

    { dry_run: @dry_run, switched: to_switch.map(&:id), already_boxd: already_boxd.map(&:id) }
  end

  private
    def parse_id(value)
      id = case value
      when Integer then value
      when String then Integer(value, 10)
      else raise Refused, "invalid agent id: #{value.inspect}"
      end
      raise Refused, "invalid agent id: #{value.inspect}" unless id.positive?
      id
    rescue ArgumentError
      raise Refused, "invalid agent id: #{value.inspect}"
    end

    def load_agents
      by_id = Agent.where(id: @agent_ids).includes(:workspace, :computer).index_by(&:id) # tenancy-ok: operator cutover switches explicitly named agent ids
      missing = @agent_ids - by_id.keys
      raise Refused, "unknown agent ids: #{missing.join(", ")}" if missing.any?

      @agent_ids.map do |id|
        agent = by_id.fetch(id)
        validate!(agent)
        agent
      end
    end

    def validate!(agent)
      computer = agent.computer
      raise Refused, "agent #{agent.id} has no computer" unless computer
      unless computer.sprites? || computer.boxd?
        raise Refused, "agent #{agent.id} uses #{computer.provider}, not sprites or boxd"
      end
      unless Computer.providers(agent).include?("boxd")
        raise Refused, "agent #{agent.id} cannot use boxd (check PI_DURABLE__COMPUTERS and PI_DURABLE__SELF_SERVE_BOXD)"
      end
    end
end
