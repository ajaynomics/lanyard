# The threads of one agent whose messages contain some words, newest first,
# a batch at a time (ContentSearch). #older is where the next batch starts, a
# plain message id, so every request stays bounded and no message is out of
# reach. Tool output is left out: it is the computer's words, not the conversation's.
class Agent::MessageSearch
  BATCH = ContentSearch::BATCH

  def initialize(agent, words, before: nil)
    messages = agent.workspace.messages.where(conversation: agent.conversations, role: %w[ user assistant ])
    messages = messages.where(id: ...before) if (before = Integer(before, exception: false))
    @search = ContentSearch.new(messages.order(id: :desc).select(:id, :conversation_id, :content), words)
  end

  def conversation_ids = @search.matching(&:content).map(&:conversation_id).uniq

  # The oldest message this batch read, when older ones are left to read.
  def older = @search.oldest&.id
end
