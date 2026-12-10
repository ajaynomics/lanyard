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

  belongs_to :conversation
  encrypts :payload, support_unencrypted_data: false
  # The person's files (Conversation::Attachments), kept for its message,
  # which takes them when the sidecar records it (Conversation#record_entry).
  has_many_attached :files
  attr_readonly :conversation_id, :request_id, :input_digest, :payload_digest, :definition_digest, :context
  validates :request_id, :input_digest, :payload_digest, :definition_digest, presence: true
  validate :envelope_is_immutable

  # author: who said it, kept on the sidecar's entry for it (agent/state.mjs's
  # MessageEntry): { userId: } for a person, { sender: } for a channel's sender.
  # owners_own: the workspace owner's own words, typed in the app in her signed-in
  # session or mailed from her address and authenticated as hers (#owners_own?).
  def self.prepare(conversation, content, request_id:, when_busy:, images: [], files: [], document_changes: true, by_person: true,
    source: nil, author: nil, voice_call: nil, owners_own: false, quiet_ok: false, owners_reminder: false, &presentation)
    raise TooLarge if source.nil? && content.to_s.bytesize > LIMIT
    raise ArgumentError unless voice_call ? when_busy == "reject" : when_busy.in?(Conversation::BUSY_MODES)
    unless request_id.is_a?(String) && request_id.present? && Conversation.utf16_length(request_id) <= 1_024
      raise DurableAssistants::PiDurable::Client::Error.new(422, "invalid_request")
    end
    conversation.reload
    blocks, digests = pictures(images)
    attachments = Conversation::Attachments.new(conversation, files, request_id: request_id)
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
    candidate.prepare_payload(presentation ? presentation.call : content, blocks, when_busy, document_changes, by_person, outside: !source.nil?, author: author,
      attached: attachments.note, human_principal: principal, voice_call_id: voice_call&.id, owners_own: owners_own, quiet_ok: quiet_ok,
      owners_reminder: owners_reminder)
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

  def computer_hold_expired
    computer = conversation.agent.reload_computer
    return unless computer

    computer.with_lock do
      next unless computer.held? && reload.waiting_for_computer? && !accepted_at

      update!(waiting_for_computer: false)
      conversation.update!(failure: Conversation::Failure::COMPUTER_HOLD_EXPIRED)
      conversation.settle(execution: "error")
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
    # Nothing to think on: no model call, and she says where to add a sign-in or key.
    return conversation.stop_for_no_plan(self) unless conversation.agent.can_think?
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
      definition = conversation.definition
      response = begin
        dispatch(definition)
      rescue DurableAssistants::PiDurable::Client::Error => error
        # A sidecar from before lookup or helpers' models (mid-deploy, the roles
        # move one at a time) refuses a key it doesn't know, before it records
        # anything. The same words go again without them; the agent goes without
        # those tools until it is updated, and helpers run on the agent's own model.
        raise if phone?
        raise unless error.category == "invalid_definition" && (definition.key?(:lookup) || definition.key?(:helperModels))
        definition = conversation.agent.definition(conversation.tools, helper_models: false, retained_browser: conversation.retained_browser?)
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
    # Refused before the sidecar admitted it: the same id may carry words only.
    destroy! if error.category == "images_unsupported" && !accepted_at
    raise Conversation::ImagesRefused, "#{conversation.agent}'s model can't look at pictures. Send words only, or choose another model in its settings." if error.category == "images_unsupported"
    Rails.logger.error "Agent #{conversation.agent_id} exceeded the declared tool limit" if error.category == "tool_limit"
    raise
  end

  def phone? = context["phone"] == true

  # The workspace owner's own words, as Rails knew when it prepared them, never
  # from what they say (Conversation#owners_message).
  def owners_own? = context["owners_own"] == true

  # Woken by her own alarm (its signed token checked, ReceivedMail#as_own_alarm) or a routine (Routine#deliver):
  # the run may end in no words (quietOk).
  def woken_by_own_schedule? = context["quiet_ok"] == true

  # Woken by a reminder her self-serve owner set herself (Agent::OwnersReminder), checked as it came in.
  def owners_reminder? = context["owners_reminder"] == true

  def verified_voice_member(proof)
    return unless phone? && durable_id.present? && durable_id == conversation.durable_id &&
      ActiveSupport::SecurityUtils.secure_compare(payload_digest, proof.fetch("submissionDigest"))

    # This reference comes from the prepared Rails row, never from the callback or the user.
    member = conversation.agent.voice_calls.find_by(id: context["voice_call_id"])&.relay_member
    member if member&.id&.to_s == proof.fetch("membershipId")
  end

  def prepare_payload(text, images, when_busy, document_changes, by_person, outside: false, author: nil, attached: "", human_principal: nil, voice_call_id: nil,
    owners_own: false, quiet_ok: false, owners_reminder: false)
    agent = conversation.agent
    summary = summary_key
    definition = conversation.definition
    expanded = agent.expand(text)
    documents = document_changes ? agent.documents.changed_since_seen.filter_map(&:context) : []
    helpers = conversation.helpers.untold.to_a
    runs = conversation.workflow_runs.untold.to_a
    date = conversation.today
    note = conversation.date_note(on: date)
    notices = +""
    notices << Helper.cancellations_for_agent(helpers) if helpers.any?
    notices << Workflow::Run.cancellations_for_agent(runs) if runs.any?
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
    # Last, and only where it fits: it never refuses a message, and one it
    # doesn't fit leaves it for the next.
    older_image = agent.computer&.untold_older_image? &&
      Conversation.utf16_length(text + Computer::OLDER_IMAGE_NOTICE) <= LIMIT
    text += Computer::OLDER_IMAGE_NOTICE if older_image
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
    self.context = context.merge("older_image" => true) if older_image
    self.context = context.merge("phone" => true, "voice_call_id" => voice_call_id) if human_principal
    self.context = context.merge("owners_own" => true) if owners_own
    # Kept with the context, which outlives the payload (#compact!), so a send in the turn can still read it.
    self.context = context.merge("quiet_ok" => true) if quiet_ok
    self.context = context.merge("owners_reminder" => true) if owners_reminder
  end

  # Prepared since its agent was paused, and unsent: Conversation#held, asked
  # afresh, since the agent may have been paused or resumed since it was loaded.
  def held?
    since = conversation.holding_since
    !accepted_at && since.present? && created_at >= since
  end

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
      conversation.helpers.where(id: context.fetch("helpers"), told_at: nil).update_all(told_at: Time.current)
      conversation.workflow_runs.where(id: context.fetch("runs"), told_at: nil).update_all(told_at: Time.current)
      acknowledge_date
      conversation.agent.computer&.image_told! if context["older_image"]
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
      with_lock do
        next if accepted_at
        update!(receipt: response, accepted_at: Time.current)
        @accepted_now = true
      end
      conversation.update!(definition_digest: sent_definition)
    end

    def acknowledge_documents
      context.fetch("documents").each do |reference|
        document = conversation.agent.documents.find_by(id: reference.fetch("document_id"))
        version = document&.versions&.find_by(id: reference.fetch("version_id"))
        document.seen!(version: version) if version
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
