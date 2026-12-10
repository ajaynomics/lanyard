# What the person's assistants did in the last seven days, for the directory's
# cards: each thread she replied in, and each peer's task she finished. Read
# for all of the person's assistants at once, so the queries don't grow with
# the cards.
class Agent::Week
  Item = Data.define(:at, :text)

  SHOWN = 3

  def initialize(person, since: 7.days.ago)
    @person, @since = person, since
  end

  def items_for(agent) = items.fetch(agent.id, []).first(SHOWN)

  private
    def items
      @items ||= (replies + finished_tasks).group_by(&:first).transform_values { |pairs| pairs.map(&:last).sort_by(&:at).reverse }
    end

    def replies
      @person.conversations.joins(:messages).where(messages: { role: "assistant", created_at: @since.. })
        .group(:id).select("conversations.*, MAX(messages.created_at) AS replied_at").map do |thread|
          [ thread.agent_id, Item.new(time(thread[:replied_at]), thread.parent_id ? "Replied in “#{thread}”" : "Replied") ]
        end
    end

    def finished_tasks
      PeerTask.inbound.where(state: "TASK_STATE_COMPLETED", updated_at: @since.., conversation: @person.conversations)
        .joins(:conversation).select("peer_tasks.*, conversations.agent_id AS agent_id").map do |task|
          [ task[:agent_id], Item.new(task.updated_at, "Finished a task for #{task.peer}") ]
        end
    end

    # A MAX over a column comes back as the database writes it.
    def time(value) = ActiveModel::Type::DateTime.new.cast(value)
end
