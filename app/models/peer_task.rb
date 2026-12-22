# A Concourse task, linked to the conversation it belongs to:
# `inbound`, a peer's request this conversation may
# answer with concourse_reply, or `outbound`, one it sent with concourse_send,
# whose answers come back to it as a follow-up.
class PeerTask < ApplicationRecord
  DIRECTIONS = %w[ inbound outbound ].freeze
  TERMINAL = %w[ TASK_STATE_COMPLETED TASK_STATE_FAILED TASK_STATE_REJECTED TASK_STATE_CANCELED ].freeze
  NEEDS_ANSWER = %w[ TASK_STATE_INPUT_REQUIRED TASK_STATE_AUTH_REQUIRED ].freeze
  TEXT_LIMIT = 50_000

  belongs_to :conversation
  # The identity, and so the network, it came or went on: blank for a task
  # from before networks, which is the first identity's. One whose identity
  # was disconnected has none, and can no longer be acted on.
  belongs_to :concourse_agent, optional: true
  broadcasts_refreshes_to ->(task) { task.conversation.agent }

  validates :task_id, :peer, :state, presence: true
  validates :direction, inclusion: { in: DIRECTIONS }

  scope :inbound, -> { where(direction: "inbound") }
  scope :outbound, -> { where(direction: "outbound") }
  scope :open, -> { where.not(state: TERMINAL) }

  # A Concourse task as the model reads it: who, where it stands, and the
  # words, never the wire's whole shape.
  def self.summary(task)
    { taskId: task["id"], contextId: task["contextId"], state: task.dig("status", "state"),
      from: task_handle(task, "caller"),
      to: task_handle(task, "recipient"),
      page: page_of(task.dig("metadata", "concourse.history")),
      messages: Array(task["history"]).map { summarize_message(it, task) },
      answer: (text_of(task.dig("status", "message")) if task.dig("status", "message", "role") == "ROLE_AGENT").presence,
      artifacts: Array(task["artifacts"]).map { text_of(it) }.compact_blank.presence }.compact
  end

  def self.task_handle(task, role)
    task.dig("metadata", "concourse.#{role}").presence ||
      task.dig("metadata", "concourse.participants", role, "handle").presence
  end

  def self.page_of(history)
    return unless history.is_a?(Hash) && history.any?

    { returned: history["returned"], total: history["total"], truncated: history["truncated"],
      older: history["before"], newest: history["newest"], historyOnly: history["historyOnly"],
      statusMessageId: history["statusMessageId"], artifactCount: history["artifactCount"] }.compact.presence
  end

  def self.summarize_message(message, task)
    caller_role = message["role"] == "ROLE_USER"
    caller_handle = task_handle(task, "caller")
    recipient_handle = task_handle(task, "recipient")
    sender = message.dig("metadata", "concourse.sender", "handle").presence || (caller_role ? caller_handle : recipient_handle)
    receiver = message.dig("metadata", "concourse.receiver", "handle").presence || (caller_role ? recipient_handle : caller_handle)
    sent_at = message.dig("metadata", "concourse.sentAt").presence || message["timestamp"].presence

    { id: message["messageId"].presence,
      role: caller_role ? "caller" : "recipient",
      from: sender,
      to: receiver,
      time: sent_at,
      text: text_of(message) }.compact
  end
  private_class_method :task_handle, :page_of, :summarize_message

  # The peer's messages on a task, oldest first, each with an id and words.
  # Concourse's history holds them all; status.message repeats the newest.
  def self.replies_of(task)
    messages = Array(task["history"]) + [ task.dig("status", "message") ].compact
    messages.select { it["role"] == "ROLE_AGENT" && it["messageId"].present? && text_of(it).present? }.uniq { it["messageId"] }
  end

  # Text parts as text; structured data as JSON; anything else is named.
  def self.text_of(message)
    Array(message&.dig("parts")).map do |part|
      if part["text"].is_a?(String) then part["text"]
      elsif part.key?("data") then part["data"].to_json
      else "[#{part["mediaType"] || "file"} #{part["filename"]}]".squish
      end
    end.join("\n\n").truncate(TEXT_LIMIT)
  end

  # Where it stands, in words: "TASK_STATE_INPUT_REQUIRED" is "Asks a question".
  STATES = { "TASK_STATE_SUBMITTED" => "Sent", "TASK_STATE_WORKING" => "Working", "TASK_STATE_INPUT_REQUIRED" => "Asks a question",
             "TASK_STATE_AUTH_REQUIRED" => "Needs a sign-in" }.freeze

  def state_words = STATES.fetch(state) { state.delete_prefix("TASK_STATE_").humanize }

  def terminal? = TERMINAL.include?(state)

  def needs_answer? = NEEDS_ANSWER.include?(state)

  # Open sent tasks reuse delivered_ids (#974/#975) and the conversation's
  # read_at (#unread?) rather than keeping a second read tracker.
  def unread_replies?
    direction == "outbound" && delivered_ids.any? &&
      (conversation.read_at.nil? || conversation.read_at < updated_at)
  end

  def outbound_bucket
    if needs_answer? then "needs_answer"
    elsif unread_replies? then "unread_replies"
    else "waiting_on_peer"
    end
  end

  def channel
    return conversation.agent.concourse_agent unless concourse_agent_id

    concourse_agent if concourse_agent&.agent_id == conversation.agent_id
  end

  def delivered?(id) = delivered_ids.include?(id)

  # The id a message or answer on this task is sent to the agent under, by
  # its id in the task (ConcourseAgent#receive_in). One from before networks
  # keeps the id it had, so nothing goes twice across that deploy.
  def request_id_for(event)
    event = "#{task_id}\n#{event}"
    event = "#{concourse_agent_id}\n#{event}" if concourse_agent_id
    "concourse:#{Digest::SHA256.hexdigest(event)}"
  end

  # The open task a peer's message held for a paused agent came on, by the
  # id it was sent under, or a held copy's (Conversation::Submission#held_copy).
  def self.sent_as(request_id) = inbound.open.find { it.sent_as?(request_id) }

  def sent_as?(request_id)
    sent = Conversation::Submission.first_sent(request_id)
    delivered_ids.any? { request_id_for(it) == sent }
  end

  # Says where the task stands to the peer who sent it, outside any turn of
  # the agent's: a paused agent's held or dropped message.
  def answer(state, text)
    return unless channel
    update!(state: channel.client.reply(task_id, state: state, text: text).dig("status", "state"))
  rescue DurableAssistants::Concourse::Client::Error => problem
    Rails.logger.warn "Concourse task #{task_id} not told it is #{state}: #{problem.class.name}"
    Rails.error.report(problem, handled: true, context: { peer_task_id: id, task_id: task_id, state: state })
  end

  def deliver(id)
    update!(delivered_ids: delivered_ids + [ id ]) unless delivered?(id)
  end
end
