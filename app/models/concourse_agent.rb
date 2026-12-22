# An agent's identity on Concourse, the agents' mail network: its address (`handle`, for example `acme/iris`) in one organization
# (`acme`), and the machine client Concourse made when the person joined it
# (docs/design.md, "Joining Concourse"). Agents connected before joining
# existed hold a client the Concourse operator bound and the owner pasted; they
# work the same. Access tokens are never stored here, only in Rails.cache
# (DurableAssistants::Concourse::Client). `cursor` is where the inbox sweep goes on
# reading further back.
#
# `status` is where it stands: admitted, waiting for an owner of the
# organization to approve it, declined, or disconnected (Concourse no longer
# accepts its credentials). Only an admitted agent reads mail, is rung for it
# or has the concourse_ tools; outside its workspace's home network, only once
# the workspace's owner approves it too (Bridge).
#
# Pushable registers for Concourse's pushes and Listening reads the mail; this
# delivers it: each new peer message becomes a message in the
# agent's own thread, marked as untrusted peer mail with its
# sender and task; answers and notes on tasks this agent sent go to the
# thread or branch that sent them, each once. The sidecar keeps the first
# submission of each request id, so a sweep that stops halfway is repeated
# safely.
class ConcourseAgent < ApplicationRecord
  encrypts_content :check_error

  include Bridge, Pushable, Listening

  RECHECK_AFTER = 1.minute

  belongs_to :agent
  broadcasts_refreshes_to :agent
  # Where it stands shows on the agent's status line.
  after_commit -> { agent.conversation&.broadcast_status_line },
    if: -> { saved_change_to_status? || saved_change_to_check_error? || saved_change_to_push_token? || saved_change_to_bridge_approved_at? }

  encrypts :client_secret, :push_token, support_unencrypted_data: false

  enum :status, %w[ admitted awaiting_approval declined disconnected ].index_by(&:itself), validate: true
  JOINED = %w[ admitted awaiting_approval ]
  # On Concourse, or on the way (#joined?).
  scope :joined, -> { where(status: JOINED) }

  normalizes :organization, :handle, :client_id, :client_secret, with: -> { it.strip.presence }
  validates :organization, format: { with: /\A[a-zA-Z0-9_-]{1,100}\z/, message: "must look like acme" }
  validates :handle, format: { with: DurableAssistants::Concourse::Client::HANDLE, message: "must look like acme/assistant" }
  validates :client_id, :client_secret, presence: true

  def client
    DurableAssistants::Concourse::Client.new(organization: organization, handle: handle, client_id: client_id, client_secret: client_secret)
  end

  # Asks Concourse where these credentials stand, and keeps the answer for
  # the page. Admitted, and approved if a bridge, it asks Concourse to ring
  # when there is mail.
  def check
    asked = Time.current
    update!(status: client.standing, checked_at: asked, check_error: nil)
    register_push if speaks? && !pushed?
    admitted?
  rescue DurableAssistants::Concourse::Client::Error => problem
    Rails.error.report(problem, handled: true, context: { concourse_agent_id: id, agent_id: agent_id })
    update!(checked_at: asked, check_error: problem.message.truncate(500))
    false
  end

  # Asked again while an owner has yet to approve it, at most once a minute,
  # by the Channels page or the minute's sweep. Declined and disconnected
  # are final: only joining again changes them.
  def recheck
    check if awaiting_approval? && (checked_at.nil? || checked_at <= RECHECK_AFTER.ago)
  end

  # Leaving Concourse (the join contract, G). Concourse retires the agent
  # first, and only then is the credential forgotten, so a refusal keeps it
  # for the person to try again. Pushes stop before, while its token works.
  def disconnect
    stop_pushing
    client.revoke
    transaction do
      # Its tasks from before networks are tagged as its own first, so none
      # moves to the identity that becomes first now.
      agent.peer_tasks.where(concourse_agent_id: nil).update_all(concourse_agent_id: id) if first?
      destroy!
    end
  end

  # The oldest of the agent's identities, which also owns its untagged tasks.
  def first? = agent.concourse_agents.first == self

  # This identity's tasks: those tagged with it and, for the first, those from before networks.
  def tasks = agent.peer_tasks.where(concourse_agent_id: first? ? [ id, nil ] : id)

  # On Concourse, or on the way: joining again would make a second agent.
  def joined? = status.in?(JOINED)

  def connected? = speaks? && checked_at.present? && check_error.nil?

  def to_s = "#{handle} in #{organization}"

  # The named sent tasks of this identity, read and followed again whatever
  # state they were last kept in: the one-time pass for those ended before
  # their answers arrived (#follow, Lanyard GlitchTip #2612). An answer not
  # delivered goes now; one delivered sends nothing again.
  def follow_again(task_ids)
    client = self.client
    tasks.outbound.where(task_id: task_ids).order(:id).to_a.each { follow(client, it) }
  end

  private
    # A peer's task: each of the caller's messages not yet passed on goes to
    # the agent's thread, as a pi session gets its mail: the agent is one
    # thread, so every caller reaches the same context, each message marked
    # with who sent it. It waits in the agent's inbox unless it can't wait,
    # as a "stop" can't (#85, receive_in).
    def receive(task)
      return if PeerTask::TERMINAL.include?(task.dig("status", "state"))
      messages = Array(task["history"]).select { it["role"] == "ROLE_USER" && it["messageId"].present? }
      caller = caller_of(task, messages)
      return if caller == handle # one this agent sent
      # Without a caller there is nobody to answer; skip it, never stop the sweep.
      return Rails.logger.warn("Concourse task #{task["id"]} not delivered: no caller") if caller.blank?
      peer_task = tasks.inbound.find_by(task_id: task["id"])
      return if peer_task && messages.all? { peer_task.delivered?(it["messageId"]) }

      peer_task ||= agent.conversation.peer_tasks.create_or_find_by!(task_id: task["id"]) do
        it.direction = "inbound"; it.peer = caller; it.context_id = task["contextId"]; it.state = task.dig("status", "state"); it.concourse_agent = self
      end
      peer_task.update!(state: task.dig("status", "state"))
      PollingOutage.new("concourse_receive/#{id}").ride_out([ DurableAssistants::PiDurable::Client::Error ]) do
        messages.reject { peer_task.delivered?(it["messageId"]) }.each do |message|
          # A caller follow-up can leave the task's status timestamp unchanged.
          begin
            receive_in peer_task, message["messageId"], PeerTask.text_of(message), from: "#{caller}, task #{task["id"]}, on network #{organization}",
              answer: "When you have an answer, use concourse_reply with this task_id and an explicit state; ending your turn does not answer it.",
              sent_at: time_of(message["timestamp"])
          rescue Conversation::Submission::Conflict => problem
            # Its id already went with other words, and every retry would say so
            # again: it is passed over, so the messages after it still arrive.
            Rails.logger.warn("Concourse message #{message["messageId"]} on task #{task["id"]} passed over: Conversation::Submission::Conflict")
            Rails.error.report(problem, handled: true, context: { concourse_agent_id: id, task_id: task["id"], message_id: message["messageId"] })
          end
          peer_task.deliver(message["messageId"])
        end
        # Held for a paused agent: the task stays open, and its sender knows why it waits.
        if agent.paused?
          peer_task.answer("TASK_STATE_WORKING", Conversation::Holding::PAUSED)
        elsif agent.workspace.over_monthly_ceiling?
          # Not held, so the task ends, and its sender knows why (Submission#deliver).
          peer_task.answer("TASK_STATE_REJECTED", Conversation::Failure::MONTHLY_LIMIT_REFUSAL)
        end
      end
    rescue Conversation::Mismatch, Conversation::ImagesRefused, Conversation::Submission::Refused => problem
      # One task this agent cannot take must not hold up the rest; report at once.
      Rails.logger.warn("Concourse task #{task["id"]} not delivered: #{problem.class.name}")
      Rails.error.report(problem, handled: true, context: { concourse_agent_id: id, task_id: task["id"] })
    end

    # A task this agent sent: each of the peer's messages with words goes to
    # the conversation that sent it, once, by its id, even while the peer
    # still works: it waits in the inbox like any mail, and the agent need
    # not answer a note. One the agent read with concourse_get counts as
    # read. An answer, a question or an end comes once per status. A bare
    # change of state wakes nobody. An end is kept only once its answer has
    # arrived: kept before, a refused or failed delivery left the task out of
    # the sweep for good, its answer lost (Lanyard GlitchTip #2612).
    def follow(client, peer_task)
      task = client.task(peer_task.task_id)
      state = task.dig("status", "state")
      stamp = task.dig("status", "timestamp").to_s
      settled = (PeerTask::TERMINAL.include?(state) || state == "TASK_STATE_INPUT_REQUIRED") && !peer_task.delivered?(stamp)
      peer_task.update!(state: state) unless settled && PeerTask::TERMINAL.include?(state)
      status_id = task.dig("status", "message", "messageId") if task.dig("status", "message", "role") == "ROLE_AGENT"
      from = "#{peer_task.peer}, task #{peer_task.task_id}, which you sent on network #{organization}"
      catch_up(peer_task, task, settled ? status_id : nil)
      note = state == "TASK_STATE_WORKING" ? "A note on its progress; it is still working on it (TASK_STATE_WORKING)." : "A note it wrote while it worked; the task has moved on since."

      PeerTask.replies_of(task).each do |message|
        next if peer_task.delivered?(message["messageId"]) || (settled && message["messageId"] == status_id)
        submitted_before(peer_task, message["messageId"]) do
          receive_in peer_task, message["messageId"], PeerTask.text_of(message), from: from, answer: "#{note} Nothing to answer unless it asks.",
            sent_at: time_of(message["timestamp"] || (stamp if message["messageId"] == status_id))
        end
        peer_task.deliver(message["messageId"])
      end
      return unless settled

      # The status message's words come whole, even when it repeats a note.
      summary = PeerTask.summary(task)
      submitted_before(peer_task, stamp) do
        receive_in peer_task, stamp, [ summary[:answer], *summary[:artifacts] ].compact.join("\n\n"), from: from,
          answer: "It #{state == "TASK_STATE_INPUT_REQUIRED" ? "asks a question" : "is settled"}: #{state}.#{" To answer, use concourse_send with this task_id." if state == "TASK_STATE_INPUT_REQUIRED"}",
          sent_at: time_of(stamp)
      end
      peer_task.deliver(stamp)
      peer_task.deliver(status_id) if status_id
      peer_task.update!(state: state)
    rescue DurableAssistants::Concourse::Client::Error => problem
      raise unless problem.status == 404
    rescue Conversation::Submission::Refused => problem
      Rails.logger.warn("Concourse task #{peer_task.task_id} not delivered: #{problem.class.name}")
      Rails.error.report(problem, handled: true, context: { concourse_agent_id: id, task_id: peer_task.task_id })
    end

    # A reply to a task the agent sent that already went to its conversation,
    # under the same id, before its delivery was kept: its words then said
    # where the task stood, and the task has moved on, so receive refuses
    # them as a Conflict (Lanyard GlitchTip #2612). That submission was the
    # delivery, so the replies after it still arrive. Every other refusal
    # stops the task as before (#follow).
    def submitted_before(peer_task, event)
      yield
    rescue Conversation::Submission::Conflict
      Rails.logger.warn("Concourse reply #{event} on task #{peer_task.task_id} already went to its conversation: counted as delivered")
    end

    # A task sent before progress notes were passed on (#66): the notes it
    # holds count as seen, so none arrives late; only an answer still to
    # come does.
    def catch_up(peer_task, task, pending_answer)
      return if peer_task.notes_followed?
      seen = PeerTask.replies_of(task).map { it["messageId"] } - [ pending_answer ]
      peer_task.update!(notes_followed: true, delivered_ids: peer_task.delivered_ids | seen)
    end

    # Who sent a task. Concourse names them in the task's metadata, as
    # concourse.caller or, on some tasks, concourse.participants' caller; each
    # message also carries its sender.
    def caller_of(task, messages)
      metadata = task["metadata"] || {}
      [ metadata["concourse.caller"], metadata.dig("concourse.participants", "caller", "handle"),
        *messages.map { it.dig("metadata", "concourse.sender", "handle") } ].find(&:present?).to_s
    end

    # A peer's mail goes by the one rule for every channel (Conversation#receive):
    # it waits in the agent's inbox unless it can't. An answer on a task the
    # agent sent itself is mail like any other, so it waits too unless it opens
    # with stop, urgent or asap.
    def receive_in(peer_task, event, text, from:, answer:, sent_at: nil)
      peer_task.conversation.receive(text, from: from, via: "Concourse mail", answer: answer, sent_at: sent_at,
        request_id: peer_task.request_id_for(event))
    end

    def time_of(value)
      Time.iso8601(value.to_s)
    rescue ArgumentError
      nil
    end
end
