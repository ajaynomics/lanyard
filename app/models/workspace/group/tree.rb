class Workspace::Group::Tree
  def initialize(threads, matches, cards, helpers: {})
    @threads = threads.index_by(&:agent_id)
    @tree = Workspace::ReportingTree.new(threads.map(&:agent))
    @cards = cards.group_by(&:conversation_id)
    @helpers = helpers
    @shown = matches ? threads.select { matches.include?(it.id) }.map(&:agent_id).to_set : active_paths(threads)
  end

  def roots
    @threads.values.select { @shown.include?(it.agent_id) && !@shown.include?(@tree.manager(it.agent)&.id) }
  end

  def reports(conversation) = listed(@tree.reports_for(conversation.agent))
  def helpers(conversation) = @helpers.fetch(conversation.id, [])
  def selected_path(conversation) = conversation ? @tree.path(conversation.agent).map(&:id) : []

  def unlisted_manager(conversation)
    manager = @tree.manager(conversation.agent)
    manager unless @shown.include?(manager&.id)
  end

  def depth(conversation) = @tree.path(conversation.agent).size - 1

  def waiting(conversation) = @cards.fetch(conversation.id, []).size
  # What its newest waiting card asks, for its row's line: the card's own
  # title, as the card, the bar and Needs you say it.
  def waiting_for(conversation)
    card = @cards[conversation.id]&.max_by(&:id)
    Invocation::Card.new(card).title if card
  end

  def waiting_below(conversation)
    reports(conversation).sum { waiting(it) + waiting_below(it) }
  end

  private
    def listed(agents) = agents.filter_map { @threads[it.id] if @shown.include?(it.id) }

    def active_paths(threads)
      threads.reject(&:archived?).flat_map { @tree.path(it.agent).map(&:id) }.to_set
    end
end
