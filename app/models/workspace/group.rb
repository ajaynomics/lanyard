class Workspace::Group
  attr_reader :workspace, :waiting

  def self.of(person, list = {}, only: nil, message_search: nil)
    waiting = person.needs_you_by_workspace
    week = Agent::Week.new(person) if list[:lens] == "cards"
    workspaces = person.workspaces.personal_first.includes(:memberships, :mail_domain)
    workspaces = workspaces.where(id: only.id) if only
    workspaces = workspaces.to_a
    threads_by_workspace = threads_for(person, workspaces, list, asking: waiting.values.flatten.to_set(&:conversation_id))
    helpers_by_conversation = helpers_for(threads_by_workspace.values.flatten)
    workspaces.map do |workspace|
      new(workspace, list, waiting: waiting.fetch(workspace.id, []),
        threads: threads_by_workspace.fetch(workspace.id, []),
        helpers: helpers_by_conversation,
        message_search: message_search, week: week)
    end
  end

  def initialize(workspace, list, waiting:, threads: nil, helpers: {}, message_search: nil, week: nil)
    @workspace, @list, @cards, @threads, @helpers, @message_search, @week = workspace, list, waiting, threads, helpers, message_search, week
    @waiting = @cards.size
  end

  def tree = @tree ||= Workspace::Group::Tree.new(threads, matches, @cards, helpers: @helpers)
  def conversations = tree.roots
  def shown? = !narrowed? || conversations.any?
  def live? = !narrowed?
  def sorted? = live? && @list[:sort].in?([ nil, "", "recent" ])

  # The newest reply timestamp rendered in this list (microseconds since epoch),
  # so WorkspaceStreamsChannel catches up rows that replied before subscribing.
  def list_cursor
    time = threads.filter_map(&:replied_at).max
    time ? (time.tv_sec * 1_000_000) + time.tv_usec : 0
  end

  # The directory's cards: an assistant each, by her own thread, with what waits on the person in any of hers.
  def agent_cards
    waiting = @cards.map { it.conversation.agent_id }.tally
    threads.reject(&:archived?).map do |thread|
      thread.agent.workspace = workspace # already loaded: her address is at its domain
      Agent::Card.new(thread, waiting: waiting.fetch(thread.agent_id, 0), week: @week.items_for(thread.agent))
    end
  end

  private
    def narrowed? = @list[:q].present? || @list[:agent_id].present? || @list[:filter].in?(%w[ waiting archived all ])

    def threads
      @threads ||= workspace.conversations.threads.includes(agent: [ :computer, :user, { workspace: { owner: :personal_workspace } } ]).with_preview.sorted_by(@list[:sort]).strict_loading.to_a
    end

    def matches
      if narrowed?
        listed = workspace.conversations.threads.filtered_by(@list[:filter])
        listed = @list[:agent_id] ? listed.where(agent_id: @list[:agent_id]) : listed.search(@list[:q])
        listed = listed.where(id: found_threads) if @message_search
        listed.ids.to_set
      end
    end

    # A match in a branch shows on its agent's thread.
    def found_threads
      workspace.conversations.where(id: @message_search.conversation_ids).select("COALESCE(conversations.root_id, conversations.id)")
    end

    def self.threads_for(person, workspaces, list, asking:)
      return {} if workspaces.empty?

      person.conversations.threads
        .where(agents: { workspace_id: workspaces.map(&:id) })
        .includes(agent: [ :computer, :user, { workspace: { owner: :personal_workspace } } ])
        .with_preview.sorted_by(list[:sort]).strict_loading
        .to_a.then { Conversation.preload_waiting_cards(it, asking:) }.group_by { it.agent.workspace_id }
    end
    def self.helpers_for(threads)
      ids = threads.map(&:id)
      return {} if ids.empty?

      Helper.own.running.where(conversation_id: ids).newest_first.to_a.group_by(&:conversation_id) # tenancy-ok: ids come from person.conversations
    end
    private_class_method :threads_for, :helpers_for
end
