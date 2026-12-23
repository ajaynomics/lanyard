# One explicit send, prepared once before the sidecar is reached. A lost
# response leaves the same envelope to retry, not instructions to send later.
class Conversation::Submission < ApplicationRecord
  encrypts_content :receipt

  class Refused < StandardError; end
  class Conflict < Refused
    def initialize = super("An earlier send with this ID has different words, pictures or source. Check the conversation before trying again.")
  end

  class TooLarge < Refused
    def initialize = super("This message and its required context are too long. Shorten the message or its saved prompt, then send again.")
  end

  LIMIT = 65_536
  # How long a send its agent's server never took is sent again (.left_behind);
  # past it, for as long again, it is given up and answered as failed (.given_up).
  RESEND_FOR = 1.hour
  # How long a send saved and not yet stamped is left to its sender (.unaccepted).
  ON_ITS_WAY = 1.minute

  belongs_to :conversation
  encrypts :payload, support_unencrypted_data: false
  # The person's files (Conversation::Attachments), kept for its message,
  # which takes them when the sidecar records it (Conversation#record_entry).
  has_many_attached :files
  attr_readonly :conversation_id, :request_id, :input_digest, :payload_digest, :definition_digest, :context
  validates :request_id, :input_digest, :payload_digest, :definition_digest, presence: true
  validate :envelope_is_immutable
  # Answered means its sender was; one with no one to answer is only given up (#give_up).
  validates :answered_back_at, absence: true, unless: :answer_back

  # Never accepted. Stamped for its thread (#deliver! sets durable_id before
  # it dispatches): the dispatch failed, as while the agent's server
  # restarts, and a caller that doesn't retry (mail, the web) or ran out of
  # tries (a text's job) leaves it there. Or never stamped, and saved over a
  # minute ago: the process ended between .prepare and #deliver, as in a
  # deploy; one saved this minute is still its sender's to send. Not one
  # waiting for its computer, which the computer's release sends
  # (Computer#release!), nor, the sweep checks, one kept back (#kept_back?).
  scope :unaccepted, -> {
    where.not(durable_id: nil).or(where(created_at: ...ON_ITS_WAY.ago)).where(accepted_at: nil, waiting_for_computer: false, answered_back_at: nil, given_up_at: nil)
  }
  scope :left_behind, -> { unaccepted.where(created_at: RESEND_FOR.ago..) }
  # Taken, its receipt kept (#accept!), and its process ended before
  # #acknowledge! recorded it: the sweep finishes it, never sending it again.
  # Not one taken this minute, which its sender is still acknowledging (and
  # settling its run), nor one past the hour.
  scope :unacknowledged, -> { where(acknowledged_at: nil, accepted_at: RESEND_FOR.ago...ON_ITS_WAY.ago).where.not(receipt: nil) }
  # Past the hour (or on a permanent refusal at once), not sent late: told as failed once (#give_up).
  # Only one that passed it within the last RESEND_FOR, so those left long before are
  # left as they are, neither sent nor answered days late.
  scope :given_up, -> { unaccepted.where(created_at: (RESEND_FOR * 2).ago...RESEND_FOR.ago) }

  # author: who said it, kept on the sidecar's entry for it (agent/state.mjs's
  # MessageEntry): { userId: } for a person, { sender: } for a channel's sender.
  # owners_own: the workspace owner's own words, typed in the app in her signed-in
  # session or mailed from her address and authenticated as hers (#owners_own?).
  def self.prepare(conversation, content, request_id:, when_busy:, images: [], files: [], document_changes: true, by_person: true,
    source: nil, author: nil, voice_call: nil, owners_own: false, quiet_ok: false, owners_reminder: false, answer_back: nil, &presentation)
    raise TooLarge if source.nil? && content.to_s.bytesize > LIMIT
    raise ArgumentError unless voice_call ? when_busy == "reject" : when_busy.in?(Conversation::BUSY_MODES)
    unless request_id.is_a?(String) && request_id.present? && Conversation.utf16_length(request_id) <= 1_024
      raise DurableAssistants::PiDurable::Client::Error.new(422, "invalid_request")
    end
    conversation.reload
    blocks, digests = pictures(images)
    # Pictures sent in the app's chat (no source) are saved like its files; a channel's pictures are left as they were.
    attachments = Conversation::Attachments.new(conversation, files, request_id: request_id, pictures: (source ? [] : images))
    access = conversation.access
    # When a message was sent is how it is shown, not which message it is: a
    # channel may only learn it from something that moves, as a Concourse
    # task's status time does when the peer writes again.
    input = { text: content, images: digests, when_busy: when_busy, source: source&.except(:sent_at),
      actor: access.actor_id, workspace: access.workspace_id, document_changes: document_changes, by_person: by_person }
    # A sender is in the source already, and the agent's own person is its actor:
    # only another person is added, so a send prepared before authors digests as it did.
    input[:author] = author[:userId] if author&.dig(:userId) && author[:userId] != access.actor_id
    input[:files] = attachments.digests if attachments.any?
    input[:quiet_ok] = true if quiet_ok
    if voice_call
      member = voice_call.relay_member
      raise Refused unless member && voice_call.agent_id == conversation.agent_id && member.workspace_id == access.agent.workspace_id

      # The speaker is not the transport actor. Never derive this principal from the question or its author.
      principal = { channel: "voice", membershipId: member.id.to_s }
      input[:human_principal] = principal
      input[:voice_call_id] = voice_call.id
    end
    digest = Agent::Canonical.digest(input)
    if (prior = conversation.submissions.find_by(request_id: request_id))
      # One prepared before the time was left out matches with that time. Once
      # it has moved, that digest can't be made again: what it says is compared.
      earlier = Agent::Canonical.digest(input.merge(source: source)) if source&.key?(:sent_at)
      return prior.match!(digest, earlier) do
        earlier && !voice_call && !prior.phone? && prior.says?(presentation ? presentation.call : content, digests, when_busy)
      end
    end

    # Expansions, file reads and diffs can be slow. Only publishing a complete
    # candidate takes the conversation lock; simultaneous prepares use its winner.
    candidate = conversation.submissions.new(request_id: request_id, input_digest: digest)
    candidate.prepare_payload(presentation ? presentation.call : content, blocks, when_busy, document_changes, by_person, outside: !source.nil?,
      channel: source&.dig(:channel), author: author,
      attached: attachments.note, human_principal: principal, voice_call_id: voice_call&.id, owners_own: owners_own, quiet_ok: quiet_ok,
      owners_reminder: owners_reminder, answer_back: answer_back)
    attachments.attach_to(candidate)
    # SQLite's write lock busy past its wait is tried once more: the request id
    # makes that safe, since it finds the send if another published it meanwhile.
    tries = 0
    begin
      conversation.with_lock do
        conversation.submissions.find_by(request_id: request_id)&.match!(digest) || candidate.tap(&:save_prepared!)
      end
    rescue ActiveRecord::StatementTimeout
      (tries += 1) < 2 ? retry : raise
    end
  end

  def save_prepared!
    save!
    @prepared_now = true
  end

  def match!(digest, earlier = nil)
    raise Conflict unless input_digest == digest || (earlier && input_digest == earlier) || (block_given? && yield)
    self
  end

  # Whether a channel's retry says what this send did, all but when it was
  # sent: its envelope's words while it keeps them, else the thread's copy
  # of them once taken. Without either, there is nothing to compare.
  def says?(text, images, when_busy)
    if payload
      sent = JSON.parse(payload)
      pictures = Array(sent["content"]).select { it.is_a?(Hash) && it["type"] == "image" }
      return false unless sent["whenBusy"] == when_busy && pictures.map { Digest::SHA256.hexdigest(Base64.decode64(it["data"])) } == images.map { it[:digest] }
      words = shown["text"]
    elsif images.none?
      words = conversation.messages.find_by(role: "user", request_id: request_id)&.content
    end
    words.present? && Conversation.untimed(Message.without_notices(words)) == Conversation.untimed(conversation.agent.expand(text))
  end

  class Paused < Refused
    def initialize = super("This agent is paused, and an old branch thread doesn't hold messages. Resume it, then send again.")
  end

  class ComputerHeld < Refused; end

  # A channel can finish receiving once the job owns its prepared envelope.
  # Raising back to the channel would lose the retry for some sources.
  def deliver_incoming(phone_current: nil)
    @phone_current = phone_current
    # A call can never be sent later by a retry, a computer release, or a resume.
    raise Refused if phone? && (!@prepared_now || !phone_current&.call || held?)
    deliver(wait_for_computer: true)
  rescue ComputerHeld
    raise if phone?
    ConversationDeliveryJob.perform_later(self)
    nil
  ensure
    @phone_current = nil
  end

  # Never answered, try after try (ConversationDeliveryJob): unless it went
  # after all, it is this message that failed, not a run, so it says so under
  # itself (Conversation#unsent) and in a notice; any turn running goes on.
  def unreachable
    return if reload.accepted_at
    # Its words already came back from the sidecar (Conversation#went found nothing failed then): it went.
    return if conversation.messages.where(role: "user").any? { self.class.first_sent(it.request_id) == request_id }
    update!(failed_at: Time.current)
    conversation.broadcast_unsent
    conversation.notify_unsent
  end

  def computer_hold_expired
    computer = conversation.agent.reload_computer
    return unless computer

    computer.with_lock do
      next unless computer.held? && reload.waiting_for_computer? && !accepted_at

      update!(waiting_for_computer: false)
      conversation.update!(failure: Conversation::Failure::COMPUTER_HOLD_EXPIRED)
      conversation.settle(execution: "error", owed: false)
    end
  end

  # Its agent is holding: it waits here, prepared, until Conversation#deliver_held
  # sends it; the job resuming it sends what comes meanwhile too. An old
  # branch thread doesn't hold (Conversation::Holding): a send there is refused
  # while its agent is paused, and may be sent again, under the same id, once resumed.
  def deliver(wait_for_computer: false)
    raise Paused if conversation.parent_id && conversation.agent.reload.paused?
    # Not held: nothing would send it when the month turns. The thread says why.
    return conversation.stop_for_monthly_ceiling if conversation.agent.workspace.over_monthly_ceiling?
    # Only a taken agent can lack a plan here (Agent#can_think?): nothing would send it, so the thread says where to add one.
    return conversation.stop_for_own_plan unless conversation.agent.can_think?
    return deliver!(wait_for_computer: wait_for_computer) unless held?
    conversation.broadcast_held
    nil
  end

  # Resuming a paused agent uses this directly, without holding its sends again.
  def deliver!(wait_for_computer: false)
    raise Refused if phone? && !@phone_current&.call

    unless accepted_at
      require_released_computer if wait_for_computer
      conversation.admit!
      with_lock do
        raise Conversation::Mismatch if durable_id && durable_id != conversation.durable_id
        update!(durable_id: conversation.durable_id, waiting_for_computer: false) if !durable_id || waiting_for_computer?
      end
      # No database transaction spans either sidecar request. A simultaneous
      # dispatch can only replay this exact body under the original ID.
      # The words go as first prepared; the agent's settings go as they are
      # now, so a late retry never puts back instructions or tools since changed.
      # The sidecar's own duplicate check does not count the definition.
      definition = (@prepared_definition.tap { @prepared_definition = nil } if @prepared_now) || conversation.definition
      response = begin
        dispatch(definition)
      rescue DurableAssistants::PiDurable::Client::Error => error
        # A sidecar from before lookup, helpers' models or ownClaude (mid-deploy, the roles
        # move one at a time) refuses a key it doesn't know, before it records
        # anything. The same words go again without them; the agent goes without
        # those tools until it is updated, and helpers run on the agent's own model.
        # A sidecar from before ownClaude has the earlier limit for every agent.
        raise if phone?
        raise unless error.category == "invalid_definition" && definition.keys.intersect?(%i[ lookup helperModels ownClaude ])
        definition = conversation.agent.definition(conversation.tools, helper_models: false, own_claude: false, retained_browser: conversation.retained_browser?)
        dispatch(definition)
      end unless accepted_at
      accept!(response, definition.fetch(:digest)) if response
    end
    acknowledge!
    # One the sidecar queued, or took while its agent holds, keeps its body,
    # to be held should the pause catch it (Conversation#hold_queued);
    # Conversation#refresh_status! lets it go.
    compact! unless receipt["status"] == "queued" || conversation.holding_since
    conversation.pull
    receipt
  rescue DurableAssistants::PiDurable::Client::Error => error
    # Status and category only: never what it said.
    label = phone? ? "Phone submission" : "Send #{id} to conversation #{conversation_id}"
    Rails.logger.warn "#{label} failed: #{error.status} #{error.category || "no category"}"
    raise Conflict if error.category == "request_conflict"
    # Refused before the sidecar admitted it: the same id may carry words only,
    # unless a channel submission needs its row to claim and answer back once.
    destroy! if error.category == "images_unsupported" && !accepted_at && !answer_back
    raise Conversation::ImagesRefused, "#{conversation.agent}'s model can't look at pictures. Send words only, or choose another model in its settings." if error.category == "images_unsupported"
    Rails.logger.error "Agent #{conversation.agent_id} exceeded the declared tool limit" if error.category == "tool_limit"
    raise
  end

  def phone? = context["phone"] == true

  # Never stamped because #deliver stopped it on purpose, each with its own
  # way back or none: held while its agent is paused (the resume sends it),
  # on a paused agent's branch thread (refused), on a thread that stands
  # stopped for no plan (Conversation#deliver_held_for_plan), or saved while
  # its workspace was over the month's ceiling, which is never sent late. That
  # one is judged as the workspace stood when it was saved, from the spend
  # recorded, not from the thread's mark, which a later reply clears.
  # Neither sent by the sweep nor told as failed.
  def kept_back?
    return false if durable_id
    held? || (conversation.parent_id && conversation.agent.paused?) ||
      conversation.failure.in?([ Conversation::Failure::PLAN_NEEDED, Conversation::Failure::TAKEN_PLAN_NEEDED ]) ||
      conversation.agent.workspace.over_monthly_ceiling?(at: created_at)
  end

  # Never taken, and past the hour: given up (given_up_at), so the sweep tries
  # it no more. A message's sender gets, on its channel, the plain line that
  # it couldn't finish (Conversation::AnswerBack#unfinished, which claims it
  # once); one typed in the app was told at once that the agent wasn't
  # reachable. Her own alarm or routine answers no one (no answer_back;
  # headless delivery picks one only as a run that ran is answered,
  # AnswerBack.owed), so nobody is told of a missed one.
  def give_up
    return if destroyed?
    update!(given_up_at: Time.current)
    Conversation::AnswerBack.new(self).unfinished if answer_back
  end

  # Refused as a conflict: the sidecar holds its request id already, with other
  # words, so it may well have reached the agent (Lanyard, GlitchTip 2544).
  # Given up, so the sweep tries it no more, and its sender is told nothing:
  # the line that it couldn't finish (#give_up) would ask for it again.
  def conflicted = update!(given_up_at: Time.current)

  # Taken from the sidecar's queue, its words never came (Conversation#let_go_of_taken_in):
  # withdrawn with a run, unread. Said once, as one that never went is; recorded
  # first, so one not recorded is never said. Given up, and a channel's sender
  # answered once (#give_up); words typed in the app have no one to answer.
  def lost
    update!(failed_at: Time.current)
    conversation.notify_unsent
    give_up
  end

  # Meant for a thread it can't go to (Conversation::Mismatch): it never will.
  # Said under itself as not sent (Conversation#unsent), and given up, so the
  # sweep tries it no more.
  def mismatched
    update!(failed_at: Time.current)
    conversation.broadcast_unsent
    give_up
  end

  # The workspace owner's own words, as Rails knew when it prepared them, never
  # from what they say (Conversation#owners_message).
  def owners_own? = context["owners_own"] == true

  # Woken by her own alarm (its signed token checked, ReceivedMail#as_own_alarm) or a routine (Routine#deliver):
  # the run may end in no words (quietOk).
  def woken_by_own_schedule? = context["quiet_ok"] == true

  # Woken by a reminder her self-serve owner set herself (Agent::OwnersReminder), checked as it came in.
  def owners_reminder? = context["owners_reminder"] == true

  # The channel a message from outside came in on ("Text", "Task alarm"); nil for words typed in the app.
  def channel = context["channel"]

  # The call that began the work this reports, where it is the agent's own reporting back: a card or question of hers
  # answered (Invocation), a helper or a workflow of hers done. Nil for anyone's message.
  def reported_call_id
    kind, id = self.class.first_sent(request_id).split(":", 2)
    case [ channel, kind ]
    when [ "Approval", "invocation" ], [ "Question", "invocation" ] then conversation.invocations.find_by(id: id)&.call_id
    when [ "Helper", "helper" ] then id
    when [ "Workflow", "workflow" ] then conversation.workflow_runs.find_by(id: id)&.call_id
    end
  end

  # Whether her words here answer a text from `number`: they go back to it by text, and this isn't an
  # alarm's or routine's turn (AnswerBack.headless). How the texting gate (Agent#text) knows an answer.
  def answers_text_from?(number)
    !channel.in?(Conversation::AnswerBack::HEADLESS_CHANNELS) &&
      answer_back&.values_at("via", "to") == [ "Text", Workspace::Contact.normalize(number) ]
  end

  def verified_voice_member(proof)
    return unless phone? && durable_id.present? && durable_id == conversation.durable_id &&
      ActiveSupport::SecurityUtils.secure_compare(payload_digest, proof.fetch("submissionDigest"))

    # This reference comes from the prepared Rails row, never from the callback or the user.
    member = conversation.agent.voice_calls.find_by(id: context["voice_call_id"])&.relay_member
    member if member&.id&.to_s == proof.fetch("membershipId")
  end

  def prepare_payload(text, images, when_busy, document_changes, by_person, outside: false, channel: nil, author: nil, attached: "", human_principal: nil,
    voice_call_id: nil,
    owners_own: false, quiet_ok: false, owners_reminder: false, answer_back: nil)
    agent = conversation.agent
    summary = summary_key
    @prepared_definition = definition = conversation.definition
    expanded = agent.expand(text)
    documents = document_changes ? Document.changed_contexts(agent) : []
    helpers = conversation.helpers.untold.to_a
    runs = conversation.workflow_runs.untold.to_a
    helpers = runs = [] unless (helpers.any? || runs.any?) && (!outside || from_her_side?(answer_back, owners_own))
    date = conversation.today
    note = conversation.date_note(on: date)
    notices = +""
    notices << Helper.cancellations_for_agent(helpers) if helpers.any?
    notices << Workflow::Run.cancellations_for_agent(runs) if runs.any?
    # Typed in the app (no source): when she wrote it, as a channel's header says (Conversation.typed_at).
    notices << Conversation.typed_at(Time.current, agent.time_zone) unless outside
    # Written earlier, from outside (Conversation.now_at): the time now, too.
    notices << Conversation.now_at(Time.current, agent.time_zone) if outside && expanded.match?(Conversation::WRITTEN_EARLIER)
    notices << note if note
    # A message from outside is cut to the room the notices leave, saying so:
    # nobody is there to shorten it, and a refusal would come back every retry.
    expanded = Conversation.within_words_limit(expanded, LIMIT - Conversation.utf16_length(notices)) if outside
    expanded += attached
    room = LIMIT - Conversation.utf16_length(expanded) - Conversation.utf16_length(notices)
    raise TooLarge if room.negative?
    changes = documents.any? ? Document.changes_for_agent(documents, room: room) : ""
    text = "#{expanded}#{changes}#{notices}"
    raise TooLarge if Conversation.utf16_length(text) > LIMIT
    transmitted = images.empty? ? text : [ ({ type: "text", text: text } if text.present?), *images ].compact
    access = conversation.access
    # The person's own words, not a channel's: the sidecar puts his steer ahead of others'.
    self.payload = JSON.generate({ requestId: request_id, content: transmitted, whenBusy: when_busy, definition: definition,
      actorId: access.actor_id, workspaceId: access.workspace_id, fromPerson: (true unless outside), author: author,
      humanPrincipal: human_principal, quietOk: (true if quiet_ok) }.compact)
    self.payload_digest = Digest::SHA256.hexdigest(payload)
    self.definition_digest = definition.fetch(:digest)
    self.context = { "documents" => documents.map { it.slice("document_id", "from_version_id", "version_id") },
      "helpers" => helpers.map(&:id), "runs" => runs.map(&:id), "date" => (date.iso8601 if note),
      "summary" => summary, "time_zone" => agent.time_zone,
      "document_changes" => document_changes, "by_person" => by_person }
    self.context = context.merge("phone" => true, "voice_call_id" => voice_call_id) if human_principal
    self.context = context.merge("owners_own" => true) if owners_own
    # Kept with the context, which outlives the payload (#compact!), so a send in the turn can still read it.
    self.context = context.merge("quiet_ok" => true) if quiet_ok
    self.context = context.merge("owners_reminder" => true) if owners_reminder
    self.context = context.merge("channel" => channel) if channel
    # Kept for Agent#texted_by?.
    self.context = context.merge("sender" => author[:sender]) if channel == "Text" && author&.dig(:sender)
  end

  # Prepared since its agent was paused, and unsent: Conversation#held, asked
  # afresh, since the agent may have been paused or resumed since it was loaded.
  def held?
    since = conversation.holding_since
    !accepted_at && since.present? && created_at >= since
  end

  # The id a send first went under, for one that went as a held copy: a
  # second pause copies the copy, so any number of ":held" come off.
  def self.first_sent(request_id) = request_id.to_s.sub(/(:held)+\z/, "")

  # A copy of this envelope, unsent, for one the sidecar gave back as its agent
  # was paused, in the mode it waited in, or took in a run the pause refused.
  # Its own id: the sidecar never takes in a submission again under the id it
  # came with. Dated at the pause: sent before it, it goes before what was held.
  def held_copy(when_busy: nil)
    when_busy = "followUp" if phone? && when_busy == "steer"
    copy_id = "#{request_id}:held"
    conversation.submissions.create_or_find_by!(request_id: copy_id) do |copy|
      copy.created_at = conversation.holding_since
      copy.payload = JSON.generate(JSON.parse(payload).merge({ "requestId" => copy_id, "whenBusy" => when_busy }.compact))
      copy.assign_attributes(input_digest: input_digest, payload_digest: Digest::SHA256.hexdigest(copy.payload),
        definition_digest: definition_digest, context: context)
    end
  end

  # What a held message says, for the list of those waiting: as the sidecar's own list has it.
  def shown
    content = JSON.parse(payload)["content"]
    blocks = content.is_a?(String) ? [ { "type" => "text", "text" => content } ] : Array(content)
    { "id" => id.to_s, "text" => blocks.select { it["type"] == "text" }.sum("") { it["text"].to_s },
      "pictures" => blocks.count { it["type"] == "image" } }
  end

  # The person drops a held message: it never reaches the agent. A Concourse
  # task is answered, once, since its sender waits on one: every message of
  # that task held goes with it, as a task rejected can't be answered after.
  # Nobody is written to by mail or in Campfire. Logged by channel, never by
  # what it said. Only while paused, under the agent's lock: once a resume
  # has begun, it may be on its way, and false says it was not dropped.
  def drop
    task = conversation.peer_tasks.sent_as(request_id)
    agent = conversation.agent
    dropped = agent.with_lock { (task ? conversation.held.select { task.sent_as?(it.request_id) } : [ self ]).each(&:destroy!) if agent.paused? }
    return false unless dropped
    task&.answer("TASK_STATE_REJECTED", "Dropped by the owner while the agent was paused.")
    Rails.logger.info "Held #{request_id[/\A(email|campfire|concourse|routine|helper|workflow):/, 1] || "person's"} message dropped from conversation #{conversation_id}"
    true
  end

  def compact!
    with_lock do
      update!(payload: nil, compacted_at: Time.current) if acknowledged_at && payload
    end
  end

  # The receipt and the context acknowledgment have separate durable points.
  # A crash between them resumes here, without admitting another message.
  def acknowledge!
    with_lock do
      return if acknowledged_at
      raise Conversation::Mismatch unless accepted_at && receipt.present?
      conversation.reload
      acknowledge_documents
      conversation.helpers.where(id: context.fetch("helpers"), told_at: nil).update_all(told_at: Time.current) if context.fetch("helpers").any?
      conversation.workflow_runs.where(id: context.fetch("runs"), told_at: nil).update_all(told_at: Time.current) if context.fetch("runs").any?
      acknowledge_date
      conversation.update!(error_told_at: nil) if context["document_changes"]
      conversation.agent.workspace.campfire_rooms.person_wrote! if context["by_person"]
      later = conversation.submissions.where.not(accepted_at: nil).where("id > ?", id).exists?
      conversation.unarchive
      # Only the request that was first accepted starts the run. One retried
      # after a crash before this point may find the run long finished, and a
      # cached acceptance is no new message to revive it.
      conversation.reset_computer_retries if @accepted_now
      conversation.settle(execution: "running") if @accepted_now && !later && !receipt["status"].in?(%w[ done cancelled error unanswered ])
      update!(acknowledged_at: Time.current)
    end
  end

  private
    # Whether a channel's message is from the workspace's own people, who alone are told what they cancelled: its answer
    # goes to one of them, or it goes nowhere and the channel vouches that the owner wrote it. Else the note waits.
    def from_her_side?(answer_back, owners_own)
      answer_back ? Conversation::AnswerBack.member?(conversation.workspace, answer_back["to"]) : owners_own
    end

    def require_released_computer
      # Preparation may have cached the computer before it was held or released.
      computer = conversation.agent.reload_computer
      return unless computer&.held?

      # A release must either see this envelope or let it go now.
      held = computer.with_lock do
        next false unless computer.held?

        update!(waiting_for_computer: true) unless phone? || waiting_for_computer?
        true
      end
      raise ComputerHeld if held
    end

    def client = DurableAssistants::PiDurable::Client.new

    def with_definition(definition)
      body = JSON.parse(payload).merge("definition" => definition)
      if phone?
        body.fetch("humanPrincipal").merge!("submissionId" => id.to_s, "submissionDigest" => payload_digest)
      end
      JSON.generate(body)
    end

    # Sent, and no answer: a sidecar slow mid-turn may have taken it after the
    # client gave up. Asked once more under the same id, it answers from its
    # record (agent/runtime.mjs submit; pi-durable admits a request id once),
    # so an accepted send is reported delivered, never delivered twice.
    def dispatch(definition)
      send_body(definition)
    rescue DurableAssistants::PiDurable::Client::Error => error
      raise unless !phone? && error.unanswered?
      Rails.logger.warn "Send #{id} to conversation #{conversation_id} got no answer; asking again under the same id"
      send_body(definition)
    end

    def send_body(definition)
      raise Refused if phone? && !@phone_current&.call
      client.submit_prepared(conversation.access, durable_id, body: with_definition(definition), phone: phone?)
    end

    def accept!(response, sent_definition)
      raise DurableAssistants::PiDurable::Client::Error.new(502) unless response.is_a?(Hash) && Agent::Access.valid_id?(response["id"].to_s)
      said_unsent = false
      with_lock do
        next if accepted_at
        said_unsent = failed_at.present?
        update!(receipt: response, accepted_at: Time.current, failed_at: nil)
        @accepted_now = true
      end
      conversation.update!(definition_digest: sent_definition)
      # Taken, it went, and so did any said before it not to have (Conversation#unsent): the open page hears the line go.
      conversation.broadcast_unsent if said_unsent || (@accepted_now && conversation.submissions.where.not(failed_at: nil).where(id: ...id).exists?)
    end

    def acknowledge_documents
      references = context.fetch("documents")
      return if references.empty?
      documents = conversation.agent.documents.includes(:seen_version).where(id: references.map { it.fetch("document_id") }).index_by(&:id)
      versions = conversation.agent.document_versions.where(id: references.map { it.fetch("version_id") }).index_by(&:id)
      references.each do |reference|
        document = documents[reference.fetch("document_id")]
        version = versions[reference.fetch("version_id")]
        document.seen!(version: version) if document && version && version.document_id == document.id
      end
    end

    def acknowledge_date
      date = context["date"]&.to_date
      return unless date
      return unless context["summary"] == summary_key && context["time_zone"] == conversation.agent.time_zone
      conversation.update!(dated_on: date) if conversation.dated_on.nil? || conversation.dated_on < date
    end

    def summary_key
      conversation.messages.where(role: "summary").order(entry_id: :desc, id: :desc).pick(:entry_key)
    end

    def envelope_is_immutable
      errors.add(:payload, "cannot change after preparation") if persisted? && will_save_change_to_payload? && payload.present?
      errors.add(:receipt, "cannot change after acceptance") if will_save_change_to_receipt? && receipt_in_database.present?
      errors.add(:durable_id, "cannot change after dispatch") if will_save_change_to_durable_id? && durable_id_in_database.present?
    end

    class << self
      private
        def pictures(files)
          raise Conversation::ImagesRefused, "Attach up to #{Conversation::IMAGES_PER_MESSAGE} pictures to one message." if files.size > Conversation::IMAGES_PER_MESSAGE
          pairs = files.map { picture(it) }
          [ pairs.map(&:first), pairs.map(&:last) ]
        end

        def picture(file)
          file.rewind
          bytes = file.read(Conversation::IMAGE_BYTES + 1)
          raise Conversation::ImagesRefused, "Each picture must be 5 MB or smaller." if bytes.bytesize > Conversation::IMAGE_BYTES
          type = Marcel::MimeType.for(StringIO.new(bytes))
          raise Conversation::ImagesRefused, "Only PNG, JPEG, WebP and GIF pictures can be sent." unless Conversation::IMAGE_TYPES.key?(type)
          [ { type: "image", data: Base64.strict_encode64(bytes), mimeType: type }, { digest: Digest::SHA256.hexdigest(bytes), type: type } ]
        ensure
          file.rewind
        end
    end
end
