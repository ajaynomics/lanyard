# A page of an agent's thread: its newest SIZE turns, or the ones before an
# entry, with the ledger calls and tool results they show looked up once for
# the page. A thread grows for as long as the agent lives, so the page shows
# the newest and earlier pages load as the person scrolls up.
#
# A turn is a person's message, a reply or a summary; a tool result comes with
# the reply that called it. So a page never starts at a result, and a call and
# its result are never on different pages.
class Conversation::Page
  SIZE = 40

  attr_reader :conversation, :before

  def initialize(conversation, before: nil)
    @conversation = conversation
    @before = before
  end

  def messages
    @messages ||= begin
      scope = shown.includes(:author, conversation: { agent: :workspace }).with_attached_images.with_attached_files
      in_turn_order((start ? scope.where(entry_id: start..) : scope).to_a)
    end
  end

  # The entry the next page up ends before; nil at the start of the thread. The lowest on the page, not the first:
  # a summary drawn above its turn comes first with a later entry.
  def earlier
    first = messages.map(&:entry_id).min
    first if first && shown.where(entry_id: ...first).exists?
  end

  # Ledger rows by call id: the page's calls, the results it shows and the
  # calls a script or a helper made inside one of them.
  def invocations
    load_invocations
    @invocations
  end

  def helpers
    load_invocations
    @helpers
  end

  # The person's message each of the page's replies answered, by the calls the
  # reply made: what a card follows, with no lookup of its own. A reply whose
  # message is on an earlier page is left for the card to look up.
  def prompts
    @prompts ||= begin
      asked = nil
      messages.each_with_object({}) do |message, prompts|
        asked = message if message.role == "user"
        message.tool_calls.each { prompts[it["id"]] = asked } if message.role == "assistant" && asked
      end
    end
  end

  def results = @results ||= messages.select { it.role == "toolResult" }.index_by(&:tool_call_id)

  # The calls the page's replies made, where their results show.
  def placed = @placed ||= messages.flat_map { it.tool_calls.pluck("id") }.to_set

  private
    def shown
      scope = conversation.messages.shown
      before ? scope.where(entry_id: ...before) : scope
    end

    def start
      @start ||= shown.where.not(role: "toolResult").reorder(entry_id: :desc).offset(SIZE - 1).pick(:entry_id)
    end

    def call_ids = placed.to_a + results.keys.compact

    def load_invocations
      return if defined?(@invocations)

      @invocations = conversation.invocations
        .includes(:approval, :answer, :dispatch, :sign_in_link, :payment_request, conversation: { agent: :workspace })
        .for_call_roots(call_ids).index_by(&:call_id)
      helper_ids = (background_helper_call_ids + @invocations.keys.filter_map { Invocation.line_call_id(it) }).uniq
      @helpers = helper_ids.any? ? conversation.helpers.where(call_id: helper_ids).index_by(&:call_id) : {}
      doc_ids = @invocations.values.filter_map { Integer(it.document_id, exception: false) }.uniq
      documents = doc_ids.any? ? conversation.agent.documents.where(id: doc_ids).index_by(&:id) : {}
      run_call_ids = @invocations.values.select { it.tool_name == "run_workflow" && it.succeeded? }.map(&:call_id)
      failed = @invocations.values.select(&:failed?)
      went = failed.any? ? conversation.invocations.succeeded.where(task_id: failed.map(&:task_id).uniq).group_by(&:task_id) : {}
      runs = run_call_ids.any? ? conversation.workflow_runs.where(call_id: run_call_ids).index_by(&:call_id) : {}

      @invocations.each_value do |invocation|
        prompts[invocation.call_id.split("/").first]&.then { invocation.prompt = it }
        line = Invocation.line_call_id(invocation.call_id)
        invocation.helper = line ? @helpers[line] : nil
        invocation.workflow_run = runs[invocation.call_id]
        doc_id = Integer(invocation.document_id, exception: false)
        invocation.document = doc_id ? documents[doc_id] : nil
        invocation.later_successes = went.fetch(invocation.task_id, []).select { it.id > invocation.id }
      end
    end

    def background_helper_call_ids
      messages.flat_map(&:tool_calls).filter_map do |call|
        call["id"] if call["name"] == "subagent" && call.dig("arguments", "background") == true
      end
    end

    # By entry, but for a summary recorded after a finished turn, which shows above that turn (Message.summary_anchor_in).
    def in_turn_order(by_entry)
      by_entry.each_with_object([]) do |message, shown|
        anchor = Message.summary_anchor_in(shown) if message.role == "summary"
        anchor ? shown.insert(shown.index(anchor), message) : shown << message
      end
    end
end
