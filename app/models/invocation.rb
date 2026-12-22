# The one ledger of tool calls. The sidecar replays a call after a crash
# (Pi Durable runs `replay: 'safe'` tools again), so each call is one row per
# (conversation, task, call): a repeat returns what was recorded, a changed
# repeat is a conflict, and a database tool's work commits with its result.
# An outside call (`effect :external`) commits that it is running and answers
# "waiting"; a job makes the call with no transaction open and rings the
# doorbell, so a slow server holds neither a write lock nor the sidecar's request.
class Invocation < ApplicationRecord
  encrypts_content :result, :preview
  encrypts :gmail_reply_grant_address, support_unencrypted_data: true

  class Conflict < StandardError; end
  class StaleApproval < Conflict; end
  # Someone other than the one person who may allow this call (Tool#approver).
  class NotTheApprover < StandardError; end
  # First outbound text to a new number requires the owner's verbal consent confirmation.
  class ConsentRequired < Conflict; end

  STATES = %w[ pending awaiting_person approved running checking_gmail_reply denied succeeded failed ].freeze
  CALL_ID = %r{\A[\w.:|+/=-]{1,512}\z}
  WAIT = 1.day # the sidecar's own wait bound (agent/runtime.mjs humanTimeoutMs)
  RESULTS_KEPT = 7.days
  RESULTS_READ_LATER = %w[ write_document edit_document request_phone_location send_email ].freeze
  # An outside call still running this long after its job began it was lost
  # to a crash before its result was recorded, perhaps after it happened. It
  # fails rather than runs again: MCP has no idempotency key, so a second run
  # could be a second email, text or post. The agent can look for its effect
  # and try again. Only a tool whose repeat is the same call
  # (Tool.safe_to_repeat) runs again.
  RUN_LIMIT = 5.minutes
  LOST = "The call stopped before its result was saved, so whether it happened is unknown. Check before trying again."
  # A call whose job has not begun it has not happened, so it waits for a busy
  # job role this long (#overdue) rather than being lost after RUN_LIMIT.
  QUEUE_LIMIT = 30.minutes
  NEVER_STARTED = "The call waited too long to start and was never made. Try again if it still matters."
  WITHDRAWN = "The agent withdrew the question."
  # An approval card the agent that raised it took back (Tool::WithdrawCard,
  # #251), because it replaced the call or no longer wants it.
  WITHDRAWN_CARD = "The agent withdrew this request before anyone answered it, so it did not run."
  # How long after a tool finds a file the sidecar may fetch it (#download_file).
  FILE_WITHIN = 10.minutes

  belongs_to :conversation
  has_one :approval, dependent: :destroy
  has_one :answer, dependent: :destroy
  # A payment's own record, made when the call starts to wait (Tool::PayByCard).
  has_one :payment_request, dependent: :destroy
  # A call place_call asked for, and its transcript (Tool::PlaceCall).
  has_one :outbound_call, dependent: :destroy
  # What it handed to an outside provider, recorded before it asked (Dispatch::TOOLS).
  has_one :dispatch, dependent: :destroy
  has_one :sign_in_link, dependent: :delete
  # Its card offered by text, to each member who may answer it (ApprovalText).
  has_many :approval_texts, dependent: :delete_all
  # The whole of what a call found, waiting for the sidecar to save it on the
  # agent's computer (#download_file): an answer too long to read whole
  # (Tool::Mcp::LongAnswer), the bytes a connector sent in its answer
  # (Tool::Mcp::FoundFile), and the files mail brought (ReceivedMail::Files).
  # Kept in Active Storage rather than in result, which the page shows and
  # the sidecar reads back on every replay, and only until the sidecar may
  # no longer fetch them (#hold_file).
  has_many_attached :held_files

  enum :state, STATES.index_by(&:itself), default: :pending
  delegate :agent, :user, :workspace, to: :conversation

  include LocationSharing
  self.filter_attributes += [ :result, :location_session_digest ]
  encrypts :saved_sign_in_check, support_unencrypted_data: false
  self.filter_attributes += [ :saved_sign_in_check ]

  # What a card asks of the person (#asks), kept as it begins waiting, so the pages that count cards (.waiting_on_person)
  # don't build every waiting agent's tools again. Answering one still asks live (Conversations::Invocations::ApprovalsController).
  before_save -> { self.asked = asks }, if: -> { will_save_change_to_state?(to: "awaiting_person") }
  after_commit :show_progress, on: %i[ create update ], unless: :location_claim_only?
  # The badge counts cards, so each one starting or stopping waiting changes it.
  after_commit -> { conversation.broadcast_badge }, on: %i[ create update ], if: -> { "awaiting_person".in?(saved_change_to_state.to_a) }
  # After show_progress, which shows the thread waiting, so the notice's badge counts it.
  after_commit :notify_person, on: %i[ create update ], if: -> { saved_change_to_state?(to: "awaiting_person") }
  after_commit :preview_later, on: %i[ create update ], if: -> { awaiting_person? && preview.nil? && tool_class && tool.previews? }
  # A payment waits on the person in Link's app, so it is sent there as soon as it waits.
  after_commit -> { PaymentRequest.open!(self) }, on: %i[ create update ], if: -> { saved_change_to_state?(to: "awaiting_person") && asks == :payment }
  # A call handed back (#hand_back) is told to the agent once it ends, however it ends.
  after_commit -> { InvocationReportJob.perform_later(self) }, on: :update, if: -> { handed_back_at && saved_change_to_state? && finished? && !withdrawn? }
  # A try that went through hides the failed ones before it from a self-serve owner's open page (#retried_after?).
  after_commit :redraw_retried, on: %i[ create update ], if: -> { saved_change_to_state?(to: "succeeded") && workspace.self_serve? }

  # Calls a person may still allow or deny, oldest first: not questions,
  # sign-ins or payments, which have their own cards.
  def self.waiting_for_approval
    awaiting_person.where(expires_at: Time.current..).includes(:approval, conversation: :agent).order(:created_at).select { it.asks == :approval }
  end

  scope :open_for_person, -> { awaiting_person.where(expires_at: Time.current..) }

  # Every card waiting on the person, oldest first: approvals, questions,
  # sign-ins and payments alike (ApprovalsController, the phone's Needs you).
  # A card from before #asked was kept is asked live.
  def self.waiting_on_person
    open_for_person.includes(:approval, conversation: :agent).order(:created_at).select { it.asked? || it.asks }
  end

  # The digest binds the whole call (who, which agent, which conversation, which
  # call, which arguments), so a replay cannot move a call elsewhere.
  def self.digest_for(conversation, task_id:, call_id:, tool:, arguments:)
    Agent::Canonical.digest({ "actorId" => conversation.agent.user_id.to_s, "workspaceId" => conversation.agent_id.to_s,
      "conversationId" => conversation.durable_id, "taskId" => task_id, "callId" => call_id, "tool" => tool, "arguments" => arguments })
  end

  def self.receive(conversation, task_id:, call_id:, tool:, arguments:, digest:, hand_back: false, screen_sign_in: nil)
    raise Conflict if tool == Approval::ToolEnable::KIND || task_id == Approval::ToolEnable::TASK
    raise Conflict unless (task_id.is_a?(Integer) || (task_id.is_a?(String) && task_id.match?(CALL_ID))) &&
      call_id.is_a?(String) && call_id.match?(CALL_ID) && tool.is_a?(String) && arguments.is_a?(Hash)
    expected = digest_for(conversation, task_id:, call_id:, tool:, arguments:)
    raise Conflict unless digest.is_a?(String) && ActiveSupport::SecurityUtils.secure_compare(expected, digest)
    if Tool::Forge.request?(tool, arguments)
      raise Conflict unless Tool::Forge.admits?(conversation, tool, arguments) &&
        forge_live?(conversation, task_id: task_id, call_id: call_id, digest: digest)
    end

    invocation = conversation.invocations.create_or_find_by!(task_id: task_id.to_s, call_id: call_id) do
      it.tool_name = tool
      it.arguments = arguments
      it.digest = expected
    end
    raise Conflict unless invocation.digest == expected
    outcome = invocation.advance(hand_back: hand_back, check_saved_screen: !screen_sign_in.nil?)
    screen_sign_in && invocation.saved_sign_in_check ? invocation.saved_sign_in.reply(screen_sign_in) : outcome
  end

  def self.forge_live?(conversation, **identity)
    DurableAssistants::PiDurable::Client.new.active_invocation?(conversation.access, conversation.durable_id, **identity)
  rescue DurableAssistants::PiDurable::Client::Error => error
    Rails.error.report(error, handled: true, context: { conversation_id: conversation.id })
    false
  end

  def forge_live?
    running? && started_at? && self.class.forge_live?(conversation, task_id: task_id, call_id: call_id, digest: digest)
  end

  # An outside call still running once the sidecar's own wait has ended: its run
  # was cancelled or ended mid-call, so no replay comes to settle it (#advance).
  # Lost, never run again; each is logged.
  def self.settle_abandoned
    where(state: %i[ running checking_gmail_reply ], updated_at: ...WAIT.ago).find_each do |invocation| # tenancy-ok: the recurring sweep covers every conversation
      settled = invocation.with_lock { invocation.update!(state: :failed, error: "#{invocation.tool_name}: #{LOST}") if invocation.calling_outside? }
      Rails.logger.info "Settled invocation #{invocation.id} (#{invocation.tool_name}) of conversation #{invocation.conversation_id} as lost" if settled
    end
  end

  def self.with_call_name(*names)
    wrapped = where(tool_name: "use_tool")
    wrapped = if connection_pool.db_config.adapter == "postgresql"
      wrapped.where(%q{(invocations.arguments ->> 'name') COLLATE "C" IN (?)}, names)
    else
      wrapped.where("json_extract(invocations.arguments, '$.name') IN (?)", names)
    end
    where(tool_name: names).or(wrapped)
  end

  # Calls whose root call id (before any "/") is in `roots`, matching
  # index_invocations_on_conversation_id_and_call_root on both adapters.
  def self.for_call_roots(roots)
    roots = Array(roots).filter_map { it.to_s.split("/").first.presence }.uniq
    return none if roots.empty?

    root = if connection_pool.db_config.adapter == "postgresql"
      "split_part(call_id, '/', 1)"
    else
      "substr(call_id, 1, instr(call_id || '/', '/') - 1)"
    end
    where("#{root} IN (?)", roots)
  end

  # A finished call keeps its result and preview for a week, past any replay
  # or file fetch; then the row stays as the record and its payload goes.
  # Some results are still read later, so those calls keep theirs: a document's
  # links the card to it, a location request's is what its card shows, files
  # found or handed over are fetched again by their place (#found_files), and a
  # send still being checked reads its own (Dispatch).
  def self.prune_results(before: RESULTS_KEPT.ago)
    kept = with_call_name(*RESULTS_READ_LATER)
    expired = where(state: %i[ succeeded failed denied ], updated_at: ...before) # tenancy-ok: the recurring sweep covers every conversation
      .where("invocations.result IS NOT NULL OR invocations.preview IS NOT NULL OR invocations.saved_sign_in_check IS NOT NULL")
      .where.not(id: kept.select(:id)).where.not(id: Dispatch.waiting.select(:invocation_id))
    # Read in Ruby, not with SQL's JSON functions, which can't see into a sealed
    # result. The stored value, pictures and all: `result` hides an MCP
    # answer's pictures. Found-file metadata stays, without the image bytes.
    expired.in_batches(of: 1000) do |batch|
      transaction do
        cleared = batch.filter_map do |invocation|
          result = invocation[:result]
          answer = result.first if result.is_a?(Array)
          if answer.is_a?(Hash) && answer.key?("found_files")
            invocation.update_columns(result: answer)
            nil
          elsif !(result.is_a?(Hash) && result.key?("found_files"))
            invocation.id
          end
        end
        batch.where(id: cleared).update_all(result: nil, preview: nil, saved_sign_in_check: nil)
      end
    end
  end

  # A card nobody answered by its time, handed back or still holding its call: it ends, and the agent is told.
  def self.settle_expired
    awaiting_person.where(expires_at: ...Time.current).find_each(&:advance) # tenancy-ok: the recurring sweep covers every conversation
  end

  # Moves the call as far as it can go now, and says where it stands.
  # SQLite's immediate transactions serialise competing replays here.
  # `hand_back`: the sidecar asks to stop waiting on this call's card.
  def advance(hand_back: false, check_saved_screen: false)
    return outcome if tool_enable?

    with_lock do
      case state
      when "pending" then begin_work(check_saved_screen: check_saved_screen)
      when "approved" then saved_sign_in_check ? saved_sign_in.finish_approved : perform
      when "running", "checking_gmail_reply" then overdue
      when "awaiting_person" then fail_with(tool&.try(:missed) || "Nobody answered in time.") if expires_at&.past?
      end
      update!(handed_back_at: Time.current) if hand_back && awaiting_person? && !handed_back_at && hands_back?
    end
    InvocationCallJob.perform_later(self) if @claimed
    outcome
  end

  # MCP keeps its pictures beside, not in, the answer. The sign-in's vault
  # binding is likewise private to Rails, not part of a tool result or trace.
  def result
    stored = super
    return stored.first if picture_result?
    return stored.except("signInBinding") if stored.is_a?(Hash) && tool_name == "sign_in_with_saved_password"
    stored
  end

  def outcome
    # Rails' to finish now, the agent told with a message (#report), on every replay too.
    # A question asked without waiting names itself, however it has ended since.
    return { status: "done", result: tool.asked, isError: false } if asked_later?
    # The card's own id goes with it, so an agent that replaces this call can
    # withdraw the card it left open (Tool::WithdrawCard).
    return { status: "handedBack", key: wait_key, card: id } if handed_back_at && !finished?
    case state
    when "succeeded" then { status: "done", result: result, isError: false, images: result_images.presence,
      fill: (true if tool_class.try(:fills?)), file: (true if file?), pay: (true if tool_class.try(:pays?)) }.compact
    when "failed" then { status: "done", result: { error: failure }, isError: true }
    # Named, so a code mode script that made several calls knows which one.
    when "denied"
      payment = payment_request if tool_class.try(:pays?)
      message = if payment&.canceled?
        "#{payment.decided_by.presence || 'The person'} cancelled the payment request."
      else
        "#{approval&.decided_by || 'The person'} declined #{call_description}."
      end
      { status: "done", result: { error: message }, isError: true }
    # Rails names the wait, and rings the doorbell under the same name.
    else { status: "waiting", key: wait_key, expiresAt: expires_at&.iso8601(3) }
    end
  end

  # The password for a fill that was cleared to run, once and soon after
  # (Tool::SignInWithSavedPassword). Nil when it was used, is too old, was
  # never cleared, or its own mail or calendar account uses it now
  # (Agent#reserved_sign_in?); the password manager is asked again each time.
  # It is asked before the approval is spent, so the approval goes only with
  # the password in hand: a failure, or an answer later than the sidecar waits
  # (Tool::SignInWithSavedPassword::FETCH_WITHIN), leaves it to use again.
  # Checked again under the lock, so of two asking at once only one gets it.
  def redeem_sign_in(screen_check: nil, screen_proof: nil, screen_target: nil)
    return saved_sign_in.redeem(screen_check:, proof: screen_proof, target: screen_target) if saved_sign_in_check

    return unless sign_in_redeemable?
    asked = Time.current
    sign_in = if result["step"] == "security_question"
      DurableAssistants::Passbolt.sign_in_by_name(agent, call_arguments["name"])
    elsif screen_check == Tool::SignInWithSavedPassword::SCREEN_CHECK && sign_in_screen?
      read_screen_sign_in(asked)
    end
    return unless sign_in
    with_lock do
      return unless sign_in_redeemable? && asked.after?(Tool::SignInWithSavedPassword::FETCH_WITHIN.ago)
      return unless result["step"] == "security_question" || sign_in_screen?
      update!(result: result.merge("filled" => true))
    end
    sign_in
  end

  def saved_sign_in = SavedSignIn.new(self)

  # Whether the password manager already holds an entry with the name this
  # ask_for_sign_in card would save, so the form can say it is updating it.
  def saved_sign_in_exists?
    name = arguments["name"].to_s
    return false if name.blank? || agent.reserved_sign_in?(name) || !DurableAssistants::Passbolt.configured?(agent)
    DurableAssistants::Passbolt.sign_ins(agent, report: false).any? { it.name.casecmp?(name) }
  rescue DurableAssistants::Passbolt::Error
    false
  end

  # The approved card, for the sidecar to type into the checkout page, once
  # and soon after the call ran (Tool::PayByCard): nil when it was used, is too
  # old, or there is no approved card. Link is asked for it each time; it is
  # never kept. As with a sign-in, Link is asked before the approval is spent,
  # and the card handed over only if it came within FETCH_WITHIN.
  def redeem_card
    return unless card_redeemable?
    asked = Time.current
    card = payment_request.card
    with_lock do
      return unless card_redeemable? && asked.after?(Tool::SignInWithSavedPassword::FETCH_WITHIN.ago)
      update!(result: result.merge("filled" => true))
    end
    payment_request.filled!(card)
  end

  # Link's answer to a payment, as a person's decision here would be: the
  # call runs, is declined, or fails, and the sidecar is told.
  def settle_payment!(outcome, error = nil)
    settle_person do
      case outcome
      when :approved then update!(state: :approved)
      when :declined then update!(state: :denied)
      else fail_with(error)
      end
    end
  end

  # A file a Google tool (McpServer::Google::FILES), the office's wiki
  # (McpServer::WikiAttachment) or one of the catalogue's (Tool.saves_file?)
  # found, or the files a connector's answer or a message carried
  # (#found_files), for the sidecar to save on the agent's computer: named
  # in the result, their bytes fetched again, and only soon after the call,
  # as a fill's password is.
  def file?
    succeeded? && result.is_a?(Hash) && (found_files.any? ||
      (result["file"].is_a?(Hash) && (tool_class.try(:saves_file?) || mcp_file_tool.present?)))
  end

  # A file's bytes, by its place in found_files (the one file otherwise): a
  # String, or a Tempfile for one too big to hold.
  def download_file(index = 0)
    return unless file? && updated_at.after?(FILE_WITHIN.ago)
    return found_download(index) if found_files.any?
    return unless index.zero?
    return tool.download(**call_arguments.symbolize_keys, saved: result["file"]) if tool_class.try(:saves_file?)
    server = mcp_file_tool.server
    return if server.held?
    return McpServer::WikiAttachment.new(server).download(call_arguments, conversation: conversation) unless server.google
    name = mcp_file_tool.listing["name"]
    McpServer::Google.new(server, conversation: conversation, tool: name).download(name, call_arguments)
  end

  # Holds what the call found for the sidecar, purged once it may no longer
  # fetch it. Purging after FILE_WITHIN, not after the first fetch, lets a
  # sidecar whose write failed partway fetch it again. Its place among the
  # call's held files, which found_files names it by.
  def hold_file(io:, filename:, content_type:)
    held_files.attach(io: io, filename: filename, content_type: content_type)
    InvocationFilePurgeJob.set(wait: FILE_WITHIN).perform_later(self)
    held_files.attachments.count - 1
  end

  # always: "agent" (every call of this tool) or "recipient" (calls reaching
  # only this call's recipients) remembers the answer (Permission).
  # `kind` is the answer given (asks): a card answers only the kind it still
  # asks for, checked live, so a tool turned off since stops every path.
  def approve!(by:, always: nil, version: nil, kind: :approval, verbal_consent: false)
    raise Conflict unless asks == kind
    raise ArgumentError, "#{always} is not offered for #{tool_name}" if always && !always_choices.include?(always)
    return tool_enable.decide!(by: by, decision: "approve", version: version) if tool_enable?
    return approve_instruction_change!(by: by) if instruction_change?
    raise Conflict unless approvable?
    raise NotTheApprover unless approvable_by?(by)
    raise ConsentRequired, Agent::FirstTextConsent::APPROVAL_ERROR if first_text_consent_needed? && !verbal_consent
    decide!("approve", by: by, verbal_consent: verbal_consent) do
      raise StaleApproval if (version || exact_preview_approval?) && !Card.new(self).current?(version)
      remember(always, by) if always
      yield if block_given?
    end
  end

  def first_text_consent_needed? = Agent::FirstTextConsent.needed?(self)

  def deny!(by:)
    tool_enable? ? tool_enable.decide!(by: by, decision: "deny") : decide!("deny", by: by)
  end

  def approvable_by?(person) = tool_enable? ? tool_enable.permitted_approver?(person) : !approver || approver == person

  # A member who turned this agent off (Settings, Notifications: Agent::NotificationPreference) hears of its card
  # nowhere, not by notice, mail or text, nor in Needs you, while another member who hears from it may answer it
  # With nobody else to answer, it reaches her as before, so it is never lost.
  def muted_for?(person)
    memberships = workspace.memberships.includes(:user).to_a
    off = agent.notification_preferences.where(membership: memberships, enabled: false).pluck(:membership_id)
    mine = memberships.find { it.user_id == person.id }
    return false unless mine && off.include?(mine.id)

    memberships.any? { it != mine && !off.include?(it.id) && it.hears_from?(agent) && approvable_by?(it.user) }
  end
  def approver = tool_enable? ? workspace.owner : tool_class && tool.approver

  def exact_preview_approval? = tool_enable? || tool_class.try(:exact_preview_approval?)
  def approval_version = Card.new(self).version

  # A tool that normally asks every time may still take a grant for exact
  # recipients. A send switch forbids even that, so no new grant can take
  # effect later when the switch is turned off.
  def always_choices
    return [] if app_owned_approval? || asks != :approval || !approvable? || tool.try(:asks_every_send?)
    [ ("recipient" if (tool.always? || tool.always_with_recipients?) && tool.recipients.any?), ("agent" if tool.always?) ].compact
  end

  def recipients = app_owned_approval? || !tool ? [] : tool.recipients
  def always_label = tool.try(:always_label)

  # The words an approval card shows: what the call would send, once fetched
  # (Tool#previews?), or else its arguments, as the tool would get them.
  def details
    return tool_enable.details if tool_enable?

    return answerable? ? instruction_proposal.details : {} if instruction_change?
    return { "Saved sign-in" => saved_sign_in.item_name, "HTTPS origin" => saved_sign_in.origin } if saved_sign_in.pinned_card?

    if (own = tool_class && tool.try(:details, arguments)) then own
    elsif preview then preview.slice("to", "cc", "bcc", "subject", "attachments", "body", "format").compact_blank
    else call_arguments.except(*(Tool::NOTE if notes_to_approver?))
    end
  end

  # What the agent wrote the person approving (Tool::NOTE), shown on the card
  # and never passed to the tool.
  def note_to_approver = (call_arguments[Tool::NOTE].presence if notes_to_approver?)

  # The arguments the tool acts on: all but the note to the approver, taken
  # out here, the one way into a tool's call, so no tool can send it.
  def action_arguments
    return arguments unless notes_to_approver?
    tool_name == "use_tool" ? arguments.merge("arguments" => call_arguments.except(Tool::NOTE)) : arguments.except(Tool::NOTE)
  end

  # A call's own approval policy may depend on its agent; connector metadata
  # still supplies the title and note when the call has none of its own.
  def approval_title
    return tool_enable.title if tool_enable?
    return unless (titled = title_class) # a turned-off tool, or an instruction change, has no title of its own; Card falls back to card_title
    # A self-serve owner reads a tool's own title only where it has one in her words (#self_serve_title); else #allow_title.
    own = workspace.self_serve? ? :self_serve_title : :approval_title
    titled.new(self).try(own, arguments) || titled.try(own, arguments)
  end

  def approval_note
    return "This changes tool settings only. Each setup action keeps its own approval rules." if tool_enable?
    return if instruction_change? && !tool_class
    tool.try(:approval_note, arguments) || tool_class.try(:approval_note, arguments)
  end

  # A card that shows what the call will do (Tool#previews?) can be allowed
  # only once that has been fetched; it can always be denied.
  def approvable?
    return answerable? && tool_enable.current? if tool_enable?
    return answerable? && instruction_proposal.current? if instruction_change?
    !(tool_class && tool.preview_required?) || preview&.key?("digest")
  end

  def delete_preview? = tool_class && tool.previews? && !tool.preview_required?

  # Fetches what the card shows, outside any transaction (InvocationPreviewJob).
  # A failure is shown on the card, which can then only be denied.
  def fetch_preview
    return unless awaiting_person? && tool&.previews?
    shown = begin
      tool.preview
    rescue McpServer::SignInNeeded, DurableAssistants::Google::Error, Mail::Field::ParseError => problem
      { "error" => problem.message.truncate(300) }
    end
    with_lock { update!(preview: shown) if awaiting_person? && preview.nil? }
  end

  # The card's What it does: the tool's own words to a self-serve owner (Tool::SendEmail#what_it_does), else its description.
  def what_it_does
    return if instruction_change? || !tool_class
    tool.try(:what_it_does) || (tool_class.try(:target, arguments["name"]) || tool_class).description.presence
  end

  # When the call was let run: the person's approval, or, on an install that
  # allows everything (Agent#allows?), the call itself, which ran at once.
  def cleared_at
    approval&.created_at || (created_at if !app_owned_approval? && agent.allows?(tool))
  end

  # Whether its agent's approvals let it run unasked now (Agent#allows?), read again each time.
  def allowed_unasked? = agent.allows?(tool)

  def answer!(selections:, text:, by:)
    settle_person { create_answer!(selections: selections, text: text.to_s, decided_by: by) && approved! }
  end

  def tool_enable? = tool_name == Approval::ToolEnable::KIND && task_id == Approval::ToolEnable::TASK
  def app_owned_approval? = tool_enable?
  def tool_enable = Approval::ToolEnable.new(self)
  def asks = app_owned_approval? ? :approval : tool_class && tool.asks

  # The card's title, as the thread shows it (invocations/_invocation): what a
  # notice says the agent needs. The tool's name, never its arguments, except
  # a question, which is the agent's words to the person.
  def card_title
    return tool_enable.title if tool_enable?
    case asked&.to_sym || asks
    when :question then arguments["question"].to_s
    when :location then "Share your location once?"
    when :sign_in then "Save a sign-in for #{agent}?"
    when :payment then "Approve a payment in Link?"
    else allow_title
    end
  end

  # What a self-serve owner's card was to send, by its call: the noun her failed card names.
  SENT_NOUNS = { "send_email" => "email", "send_text" => "text" }.freeze

  # A self-serve owner's card she allowed that then failed: what didn't happen and what she can do, never the error.
  # Asked again, her agent tries the call again (it was told the failure, Invocation#failure).
  def failed_line
    if (noun = SENT_NOUNS[call_name])
      "This #{noun} didn’t go out. Ask #{agent.name} to send it again."
    elsif call_name == "calendar_save_event"
      "This event wasn’t saved. Ask #{agent.name} to try again."
    else
      "This didn’t go through. Ask #{agent.name} to try again."
    end
  end

  # A self-serve owner's titles, in the approved words: never a tool's name.
  SELF_SERVE_TITLES = { "send_email" => "Send this email?", "send_text" => "Send this text?", "forget_note" => "Forget this note?",
    "remove_routine" => "Stop this reminder?", "add_routine" => "Set a reminder?" }.freeze

  # An approval card with no title of its own: the tool's name, except to a
  # self-serve owner, who reads what it does, or the service it acts in.
  def allow_title
    if workspace.self_serve?
      return "Answer this invite?" if call_name.end_with?("__respond_to_event") # its event's title isn't in the call
      SELF_SERVE_TITLES[call_name] || service&.then { "Go ahead in #{it}?" } || "Go ahead?"
    else
      "Allow #{tool_name == "use_tool" ? ApplicationController.helpers.tool_label("use_tool", arguments) : tool_name.humanize(capitalize: false)}?"
    end
  end

  # A connector's service as people know it, from the gallery (config/connectors.yml):
  # "Google Calendar"; IMAP's, in the approved words, "your email". A connector the gallery doesn't list has none.
  SERVICE_WORDS = { "IMAP (headers only)" => "your email" }.freeze

  def service
    connector = call_name[/\Amcp__([a-z0-9_]+?)__/, 1] or return
    server = workspace.mcp_servers.find_by(name: connector)
    label = server ? server.gallery&.last&.dig(:label) : DurableAssistants.config(:connectors, :gallery, default: {})[connector.to_sym]&.dig(:label)
    SERVICE_WORDS.fetch(label, label)
  end

  def answerable? = awaiting_person? && expires_at&.future?

  def finished? = succeeded? || failed? || denied?

  # Failed, then made again later in its turn, and that went through: a self-serve owner sees how the turn ended,
  # not each try (invocations/_invocation). Made again is the same tool (#call_name), for the
  # same people and the same words: a send to someone else that went never hides one that didn't.
  # Moved in time (RETRY_MAY_MOVE) only after a refusal of its time (Tool::AddRoutine.retimed?): "Take meds" at 8am
  # that failed for any other reason is not the 8pm one.
  RETRY_MAY_MOVE = %w[ at schedule ].freeze
  def retried_after? = failed? && later_successes.any? { it.same_call?(self) }

  # The calls that went through later in its turn (#retried_after?). A page sets it for its failed cards from one
  # lookup (Conversation::Page#invocations).
  attr_writer :later_successes

  def later_successes
    return @later_successes if defined?(@later_successes)
    @later_successes = later_in_turn.succeeded.to_a
  end

  # Its result went with the week's prune (.prune_results).
  def result_cleared? = succeeded? && result.nil? && updated_at.before?(RESULTS_KEPT.ago)
  def calling_outside? = running? || checking_gmail_reply?

  # A question asked without waiting (Tool::AskPerson#later?): its call ended
  # at once, naming it, and its card is Rails' to finish, as a handed-back
  # approval's is. Its answer, or its end, is told to the agent (#report).
  def asked_later? = asks == :question && handed_back_at.present?

  # An approval card raised by a call of the agent's own, or of a script it
  # ran: the one kind of approval an agent may take back itself
  # (Tool::WithdrawCard). Never a helper's, whose calls are the helper's, and
  # never a card that asks :sign_in or :payment, which are settled where they
  # are answered: the person's own form, and Link's app. A card that asks for
  # approval is this form's, however it reads: ask_outside_for_sign_in asks
  # :approval, and issues its link only once allowed, so taking it back leaves
  # nothing behind.
  def own_approval_card? = !app_owned_approval? && asks == :approval && self.class.agents_own?(call_id)

  # A card the agent that raised it may close unanswered: still open, and one
  # of those two kinds. Read inside the lock a decision takes (#settle_person),
  # so a withdrawal and an approval racing cannot both win.
  def withdrawable? = answerable? && (asked_later? || own_approval_card?)

  # The agent settled it itself (Tool::WithdrawQuestion, Tool::WithdrawCard):
  # the card closes unanswered and can no longer be allowed or answered, and
  # nothing is told back to the agent that withdrew it.
  def withdraw!
    with_lock { withdrawable? ? fail_with(asked_later? ? WITHDRAWN : WITHDRAWN_CARD) : raise(Conflict) }
    # A card never handed back still holds a wait in the sidecar: its call is
    # told at once, as a person's answer tells it. A handed-back one has none.
    InvocationWakeJob.perform_later(self) unless handed_back_at
  end

  def withdrawn? = failed? && error.in?([ WITHDRAWN, WITHDRAWN_CARD ])

  # A card that waited past its time and ended with the line its tool gives one (Tool::AddRoutine#missed).
  def missed? = failed? && approval.nil? && (line = tool&.try(:missed)).present? && error == line

  # Allowed by a person, then failed as it ran (invocation 54): said so, to
  # the agent and on the card, so neither reads it as never approved.
  def failed_after_approval? = failed? && approval&.decision == "approve"

  # The error as the agent is told it.
  def failure = failed_after_approval? ? "Approved, but it failed: #{error}" : error

  # A question asked without waiting that closed unanswered, withdrawn or
  # expired. It is stored as failed so it can't be answered, but nothing went
  # wrong: the agent carried on, and its line reads as a finished step.
  def closed_unanswered? = failed? && asked_later?

  # What the opened-up line calls its error text: a question that closed
  # unanswered says how, so nothing reads as gone wrong.
  def error_label
    if withdrawn? then "Withdrawn"
    elsif closed_unanswered? then "Expired"
    else "Error"
    end
  end

  # Whether the agent need not wait on this card: an approval of a call of
  # its own, or of a script it ran (not a helper's: a helper's result is the
  # helper's, and its messages its own), whose result is all it reads.
  # A sign-in to fill, a payment or a file to save needs the sidecar after
  # it runs, and a question's answer is what the agent waits for, so those
  # hold the agent's step until the person answers, as before.
  def hands_back?
    own_approval_card? && !tool_class.try(:fills?) && !tool_class.try(:pays?) &&
      !tool_class.try(:saves_file?) && mcp_file_tool.nil?
  end

  # Tells the agent how a handed-back call ended, once (InvocationReportJob):
  # a steer, read at its next step, or the start of a turn if it is idle.
  def report
    return report_question if asked_later?
    pictures = result_images.map { StringIO.new(Base64.strict_decode64(it.fetch("data"))) }
    conversation.receive(from: "the card you stopped waiting on", via: "Approval", request_id: "invocation:#{id}", when_busy: "steer",
      source: { invocation_id: id }, images: pictures) do
      called = call_description
      body = case state
      when "succeeded" then "#{approval&.decided_by || 'The person'} allowed #{called}, and it ran once. Its result:\n\n#{result.is_a?(String) ? result : result.to_json}"
      when "denied" then "#{approval&.decided_by || 'The person'} declined #{called}. It did not run."
      else "#{called} did not run to the end: #{failure}"
      end
      [ body, "It answers a call you made earlier, which stopped waiting on its card so you could read your messages. Tell the person what matters." ]
    end
  end

  # Marked with the question's id, as the agent was given it: the agent
  # decides whether the answer still matters. Steered, as a handed-back
  # approval's is, and from no person: a question is no approval, so its
  # answer is read as words from the card, never an instruction.
  def report_question
    conversation.receive(from: "your question #{id}", via: "Question", request_id: "invocation:#{id}", when_busy: "steer",
      source: { invocation_id: id }) do
      asked = %(your question #{id}, "#{arguments["question"]}")
      if succeeded?
        [ "#{answer&.decided_by || 'The person'} answered #{asked}:\n\n#{answer}",
          "It answers a question you asked without waiting. Decide whether it still matters; if you settled it meanwhile, carry on without it." ]
      elsif expires_at&.past?
        [ "#{asked.upcase_first}, expired: nobody answered in time. Its card is closed and it can no longer be answered.",
          "Ask again only if it still matters." ]
      else
        [ "#{asked.upcase_first}, closed unanswered: #{error}", "Ask again only if it still matters." ]
      end
    end
  end

  attr_reader :gmail_replying

  def gmail_reply_dispatch_recorder(server)
    ->(**attributes) { record_scoped_gmail_reply(server, **attributes) } if @scoped_gmail_reply
  end

  # A claimed outside call, made by InvocationCallJob with no transaction
  # open. Its result is recorded only if the call is still this one's to
  # finish; one lost past RUN_LIMIT has already failed.
  def call_outside
    return unless start
    raise Tool::Refusal, "#{tool_name} is no longer available." unless tool_class && tool.permitted?
    return if checking_gmail_reply? && !prepare_gmail_reply
    return if changed_since_approved?
    result = tool.call(**action_arguments.symbolize_keys)
    with_lock { update!(state: :succeeded, result: result) if calling_outside? }
  rescue Tool::Refusal => refusal
    log_failure(refusal.cause || refusal)
    with_lock { fail_with(refusal.message) if calling_outside? }
  rescue => error
    # Any other error fails the call too, at once, saying it may have
    # happened, rather than leaving it running until RUN_LIMIT.
    log_failure(error)
    Rails.error.report(error, context: { invocation_id: id, tool: tool_name })
    with_lock { fail_with("#{tool_name} failed (#{error.class}). It may or may not have happened; check before trying again.") if calling_outside? }
  end

  # The sidecar's name for the wait this call holds (agent/extensions.mjs).
  def wait_key = "#{task_id}:#{call_id}"

  def tool_class = conversation.tool(tool_name)

  # The class a card's title comes from. A built-in's is known by its name, so
  # a list of rows asks every waiting card's title without building each
  # conversation's tools; a connector's, or use_tool's, only those tools know.
  def title_class
    built_in = Tool::Catalog.built_in(tool_name) unless tool_name == "use_tool"
    return tool_class unless built_in
    built_in unless agent.tool_off?(tool_name)
  end

  # Its name and arguments as the tool it reaches gets them: through use_tool,
  # which reached a looked-up tool before tool_search and is kept in older
  # threads, the tool it names and the arguments it passed on.
  def call_name = tool_name == "use_tool" ? arguments["name"].to_s : tool_name
  def call_arguments = tool_name == "use_tool" ? arguments["arguments"].to_h : arguments
  def instruction_change? = call_name == Tool::ChangeYourself.tool_name

  # The files the sidecar read for this call (Tool.reads_files).
  def uploads = conversation.uploads.where(task_id: task_id, call_id: call_id)

  # The page element for this call, named by the model's call id so the
  # assistant message that made the call can hold it before this row exists.
  def self.dom_target(call_id) = "tool_call_#{Digest::SHA256.hexdigest(call_id.to_s).first(16)}"
  def dom_target = self.class.dom_target(call_id)

  # A call made inside another is named under it, `<parent>/<own>`: a code
  # mode script's calls (`<script>/c<n>`), a helper's (`<helper>/<call>`), a
  # script a helper ran (`<helper>/<script>/c<n>`). One rule for all three.
  def self.parent_call_id(call_id) = call_id.to_s.rpartition("/").first.presence

  # A call the agent made itself, or a code mode script of its own made
  # (`<script>/c<n>`, the name pi-durable's code mode gives it), not a
  # helper's. The sidecar asks to hand back only these; this is Rails' check.
  def self.agents_own?(call_id) = !parent_call_id(call_id) || call_id.to_s.match?(%r{\A[^/]+/c\d+\z})

  # The run a run_workflow call started (Tool::RunWorkflow), drawn on its line.
  # A page sets it from the runs it preloads (Conversation::Page#invocations).
  attr_writer :workflow_run

  def workflow_run
    return @workflow_run if defined?(@workflow_run)
    @workflow_run = (conversation.workflow_runs.find_by(call_id: call_id) if tool_name == "run_workflow" && succeeded?)
  end

  # The person's message the reply that made this call answered. A page sets
  # it for its cards from the turns it holds (Conversation::Page#invocations).
  attr_writer :prompt

  def prompt
    return @prompt if defined?(@prompt)
    reply = conversation.messages.placing(self.class.line_call_id(call_id) || call_id).last
    @prompt = reply && conversation.messages.where(role: "user", entry_id: ...reply.entry_id).order(:entry_id).last
  end

  # Who sent the text this call follows, written as screens write a number, when
  # they are outside her workspace (Message#from_someone_else?); nil otherwise.
  def outside_texter
    return unless prompt&.incoming&.channel == "Text" && prompt.from_someone_else?
    sender = prompt.incoming.sender.to_s
    if (contact = Workspace::Contact.normalize(sender)) then Workspace::Contact.label(contact)
    elsif sender.match?(/\A\d+\z/) then "+#{sender}"
    else sender
    end
  end

  # The background helper that made this call, if one did (Helper). A page sets
  # it from the helpers it preloads (Conversation::Page#invocations).
  attr_writer :helper

  def helper
    return @helper if defined?(@helper)
    line = self.class.line_call_id(call_id)
    @helper = (conversation.helpers.find_by(call_id: line) if line)
  end

  # The document a write_document or edit_document call left (DocumentsHelper).
  attr_writer :document

  def document_id
    result.stringify_keys["document_id"] if tool_name.in?(%w[ write_document edit_document ]) && result.is_a?(Hash)
  end

  def document
    return @document if defined?(@document)
    @document = (agent.documents.find_by(id: document_id) if document_id.present?)
  end
  def parent_call_id = self.class.parent_call_id(call_id)

  # The line a nested call is listed in: the outermost, the call the agent's
  # reply made, which is always on the page. A line in between (a script a
  # helper ran) is live only and redrawn as it runs, so what is listed inside
  # it would be lost.
  def self.line_call_id(call_id) = (call_id.to_s.split("/").first if parent_call_id(call_id))

  def trace_status
    case state
    when "succeeded" then "done"
    # Withdrawn or closed unanswered: the step ended as it was meant to, so no error dot.
    when "failed" then withdrawn? || closed_unanswered? ? "done" : "error"
    when "denied" then "error"
    when "awaiting_person" then "pending"
    else "running"
    end
  end

  # The card in the thread shows where the call stands now; a payment's own changes ask too (PaymentRequest).
  # A card that starts or stops waiting moves the thread's attention, never its
  # run (Conversation::Activity): answering the last one shows whatever the
  # agent's run is, idle if it ended meanwhile. The line above the box follows,
  # and the list's row, whose line names the newest card, even while the
  # thread stays waiting.
  def show_progress
    show
    return unless awaiting_person? || state_before_last_save == "awaiting_person"
    redrawn = conversation.settle
    conversation.broadcast_needs_you
    conversation.broadcast_row if !redrawn && saved_change_to_state?
  end

  def show
    if (line = self.class.line_call_id(call_id))
      # Listed inside its line; appending an element already there replaces it.
      broadcast_append_to conversation, target: "#{self.class.dom_target(line)}_calls", partial: "invocations/invocation", locals: { invocation: self }
    else
      broadcast_action_to conversation, action: :refetch, target: dom_target, render: false,
        attributes: { src: Rails.application.routes.url_helpers.conversation_invocation_path(conversation, self) }
    end
  end

  protected
    def same_call?(other)
      moved = (failed? ? self : other).retimed? ? RETRY_MAY_MOVE : []
      other.call_name == call_name && other.call_arguments.except(*moved) == call_arguments.except(*moved)
    end

    def retimed? = Tool::AddRoutine.retimed?(error)

  private
    def tool = @tool ||= tool_class&.new(self) # nil once its tool is turned off; a waiting card still shows until it expires

    def later_in_turn = conversation.invocations.where(task_id:, id: id.next..)

    # Its failed tries earlier in the turn, redrawn now that they no longer show (#retried_after?).
    def redraw_retried
      conversation.invocations.failed.where(task_id:, id: ...id).select { same_call?(it) }.each(&:show)
    end

    def instruction_proposal = Tool::ChangeYourself::Proposal.new(self)

    # Its arguments hold the whole proposed text, which the agent and the card need not see again.
    def call_description = instruction_change? ? call_name : "#{tool_name} #{arguments.to_json}"

    # Allowed only while the proposal still matches the saved text; otherwise
    # the card fails, so it can never run later against a newer edit.
    def approve_instruction_change!(by:)
      stale = false
      settle_person do
        proposal = instruction_proposal
        raise NotTheApprover unless proposal.approvable_by?(by)
        if proposal.current?
          create_approval!(decision: "approve", decided_by: by)
          approved!
        else
          stale = true
          fail_with(Tool::ChangeYourself::Proposal::STALE)
        end
      end
      raise StaleApproval, error if stale
    end

    def sign_in_redeemable?
      !agent.computer&.guest_screen_selected? && !agent.reserved_sign_in?(call_arguments["name"]) &&
        succeeded? && tool_class.try(:fills?) && result.is_a?(Hash) &&
        !result.key?("filled") && cleared_at&.after?(Tool::SignInWithSavedPassword::FILL_WITHIN.ago)
    end

    def sign_in_screen?
      computer = agent.computer
      (computer&.screen? || computer&.relays_browser?) && !computer.held? && !agent.paused?
    end

    def read_screen_sign_in(asked)
      tool = Tool::SignInWithSavedPassword
      binding = self[:result]["signInBinding"]
      return unless binding.is_a?(Hash) && binding["id"].present?

      # The callback cannot select a different saved item or origin. The
      # checked screen used the addresses from this approval result only.
      DurableAssistants::Passbolt.screen_sign_in(agent, binding["id"]) do |metadata, server|
        reload
        sign_in_redeemable? && sign_in_screen? && asked.after?(tool::FETCH_WITHIN.ago) &&
          self[:result]["signInBinding"] == binding && tool.binding(server, metadata) == binding["digest"]
      end
    end

    def card_redeemable?
      succeeded? && tool_class.try(:pays?) && result.is_a?(Hash) && !result.key?("filled") &&
        updated_at.after?(Tool::SignInWithSavedPassword::FILL_WITHIN.ago) && payment_request&.approved?
    end

    def picture_result?
      stored = self[:result]
      stored.is_a?(Array) && stored.size == 2 && stored.first.is_a?(Hash) && stored.last.is_a?(Array) && call_name.start_with?("mcp__")
    end

    def result_images = picture_result? ? self[:result].last : []

    # Only a built-in that asks for approval declares the note; a connector's
    # own argument of the same name is its own.
    def notes_to_approver? = tool_class.try(:notes_to_approver?)

    # The connector's tool behind the call, and of a Tool::Mcp::Group, the
    # chosen account's.
    def mcp_tool
      found = tool_class
      found = found.member(call_arguments) if found.is_a?(Tool::Mcp::Group)
      found if found.is_a?(Tool::Mcp)
    end

    # One of the connector's file tools (Tool::Mcp#finds_file?).
    def mcp_file_tool = mcp_tool&.then { it if it.finds_file?(call_arguments) }

    # The files a connector's answer carried, and its long answer
    # (Tool::Mcp::FoundFile, LongAnswer): each held here, or linked on the
    # connector's own address (McpServer::LinkedFile). And the files mail
    # brought or a person attached, on a row of their own (Conversation::Handover), all held here.
    def found_files
      return [] unless result.is_a?(Hash) && result["found_files"].is_a?(Array) && (Conversation::Handover.row?(self) || mcp_tool)
      result["found_files"].select { it.is_a?(Hash) && (it["held"].is_a?(Integer) || it["link"].is_a?(String)) }
    end

    def found_download(index)
      entry = result["found_files"][index] if index >= 0
      return unless found_files.include?(entry)
      entry.key?("held") ? held_download(entry["held"]) : McpServer::LinkedFile.new(mcp_tool.server).download(entry["link"])
    end

    # Streamed from storage to a Tempfile, never whole in memory.
    def held_download(place)
      held = held_files.attachments.order(:id).offset(place).first or return
      file = Tempfile.new("held-file", binmode: true)
      held.download { file.write(it) }
      whole = file.tap(&:flush).tap(&:rewind)
    ensure
      file&.close! unless whole
    end

    def notify_person = conversation.notify_needs_you(self)

    def preview_later = InvocationPreviewJob.perform_later(self)

    # The person approved what the card showed. If it is no longer what would
    # go, that approval is void: the call waits again, on a card showing it now.
    def changed_since_approved?
      return false unless preview&.key?("digest") && tool.previews?
      now = begin
        tool.preview
      rescue McpServer::SignInNeeded, DurableAssistants::Google::Error, Mail::Field::ParseError => problem
        raise Tool::Refusal, "Couldn't check the draft again before sending, so it wasn't sent: #{problem.message}"
      end
      return false if now["digest"] == preview["digest"]
      with_lock do
        next unless running?
        approval&.destroy!
        self.approval = nil
        update!(state: :awaiting_person, preview: now.merge("changed" => true), expires_at: WAIT.from_now)
      end
      true
    end

    def begin_work(check_saved_screen: false)
      return saved_sign_in.expire if saved_sign_in_check
      return fail_with("#{tool_name} is not one of this agent's tools.") unless tool_class
      problems = tool_class.errors_for(arguments)
      return fail_with("Invalid arguments: #{problems.to_sentence}") if problems.any?
      return fail_with("#{tool_name} is not available here.") unless tool.permitted?
      return fail_with(tool.refusal) if tool.refusal
      return fail_with(tool.contact_refusal) if tool.contact_refusal
      return saved_sign_in.start if check_saved_screen && saved_sign_in.eligible?
      if (grant = gmail_reply_grant)
        # An old worker in a rolling deploy only sends from running.
        return claim(state: :checking_gmail_reply, checking_gmail_reply_grant_id: grant.id)
      end
      return wait_on_person if asks && !(asks == :approval && agent.allows?(tool))
      perform
    end

    def gmail_reply_grant = GmailReplyGrant.for_call(mcp_tool, conversation, call_arguments)

    # Check the thread off the request path and outside SQLite's write lock.
    # Compose from the same metadata that passed the check, not a second read.
    def prepare_gmail_reply
      grant = gmail_reply_grant
      checked_id = checking_gmail_reply_grant_id
      replying = grant.replying(call_arguments) if grant&.id == checked_id
      with_lock do
        next false unless checking_gmail_reply? && checking_gmail_reply_grant_id == checked_id
        @tool = nil if grant&.conversation_scoped?
        raise Tool::Refusal, "#{tool_name} is no longer available." unless tool_class && tool.permitted?
        raise Tool::Refusal, tool.contact_refusal if tool.contact_refusal
        if replying && gmail_reply_grant&.attributes == grant.attributes
          @gmail_replying = replying
          if grant.conversation_scoped?
            @scoped_gmail_reply = grant
          else
            update!(gmail_reply_grant_address: grant.address)
          end
          true
        else
          restore_gmail_reply_approval
          false
        end
      end
    end

    # A file read may have waited after the thread check. Recheck under the same
    # lock as dispatch, so a revoke before dispatch never sends or leaves an audit note.
    def record_scoped_gmail_reply(server, **attributes)
      with_lock do
        next unless checking_gmail_reply?
        current = gmail_reply_grant
        if current_scoped_gmail_reply?(current, server)
          update!(gmail_reply_grant_address: current.address)
          Dispatch.record(self, **attributes)
        else
          restore_gmail_reply_approval
          nil
        end
      end
    end

    def current_scoped_gmail_reply?(grant, server)
      checked = @scoped_gmail_reply
      grant && grant.id == checking_gmail_reply_grant_id && grant.attributes == checked.attributes &&
        server.id == grant.mcp_server_id && server.oauth_tokens == checked.mcp_server.oauth_tokens &&
        grant.mcp_server.oauth_tokens == server.oauth_tokens
    end

    def restore_gmail_reply_approval
      if dispatch
        fail_with("#{tool_name}: #{LOST}")
      else
        self.checking_gmail_reply_grant_id = self.gmail_reply_grant_address = nil
        wait_on_person
      end
    end

    def perform
      return fail_with("#{tool_name} is no longer available.") unless tool_class && tool.permitted?
      return fail_with(tool.contact_refusal) if tool.contact_refusal
      # A savepoint rolls back both the text and its revision before a known
      # error is recorded below.
      if tool_class == Tool::ChangeYourself
        transaction(requires_new: true) { finish_database_call }
      elsif tool_class.effect == :external
        claim
      else
        finish_database_call
      end
    rescue Tool::Refusal, ActiveRecord::RecordInvalid, ActiveRecord::RecordNotFound => refusal
      reload if instruction_change?
      fail_with(refusal.message)
    end

    def finish_database_call
      update!(state: :succeeded, result: tool.call(**action_arguments.symbolize_keys))
    end

    # A question asked without waiting is handed back from the start: the
    # agent carries on, and Rails finishes the card (#asked_later?).
    def wait_on_person
      update!(state: :awaiting_person, expires_at: (tool.try(:expires_in) || WAIT).from_now, handed_back_at: (Time.current if tool.try(:later?)))
    end

    # A running call the sidecar asks about again. One claimed by code from
    # before claimed_at (#238) is judged as one already begun.
    def overdue
      if claimed_at && !started_at
        wait_for_job
      elsif (started_at || updated_at) < RUN_LIMIT.ago
        lost
      end
    end

    # Its job has not begun the call, so nothing has gone: behind a busy job
    # role it waits, and is queued again if its job is gone. Past QUEUE_LIMIT
    # it ends, saying it was never made.
    def wait_for_job
      return if claimed_at > RUN_LIMIT.ago
      if claimed_at < QUEUE_LIMIT.ago
        fail_with("#{tool_name}: #{NEVER_STARTED}")
      elsif !InvocationCallJob.queued?(self)
        Rails.logger.warn("Invocation #{id}: #{tool_name}'s job was gone before it began; queued again")
        @claimed = true
      end
    end

    def lost
      tool_class.try(:safe_to_repeat?) ? perform : fail_with("#{tool_name}: #{LOST}")
    end

    # A replay that arrives meanwhile is told to wait, rather than calling again.
    # The sidecar holds that wait as it holds a person's (CONTRACT.md).
    def claim(state: :running, **checks)
      now = Time.current
      update!(state: state, claimed_at: now, started_at: nil, updated_at: now, **checks)
      @claimed = true
    end

    # The job begins the call, recorded before anything leaves, so a call
    # running past RUN_LIMIT is known to have perhaps happened. A job run
    # again (a worker that died mid-call) goes on as before, from the first
    # start; Dispatch keeps its sends from going twice. A job is queued again
    # only for a call never begun (#wait_for_job).
    def start
      with_lock do
        next false unless calling_outside?
        next false if started_at && tool_class.try(:start_once?)
        update!(started_at: Time.current) unless started_at
        true
      end
    end

    # One line whoever runs the install can read without the error tracker:
    # the error's class and the server's status, never the call's arguments
    # or anything read or written.
    def log_failure(error)
      status = error.try(:status)
      Rails.logger.warn("Invocation #{id}: #{tool_name} failed: #{error.class}#{" (HTTP #{status})" if status.is_a?(Integer)}")
    end

    def fail_with(message)
      update!(state: :failed, error: message.to_s.truncate(1_000))
    end

    def decide!(decision, by:, verbal_consent: false)
      settle_person do
        create_approval!(decision: decision, decided_by: by,
          verbal_consent_at: (Time.current if decision == "approve" && verbal_consent))
        yield if block_given?
        if decision == "approve" && saved_sign_in_check
          saved_sign_in.finish_approved
        else
          update!(state: decision == "approve" ? :approved : :denied)
        end
      end
    end

    def remember(always, by)
      (always == "agent" ? [ "" ] : tool.recipients).each do |recipient|
        agent.permissions.create_or_find_by!(tool_name: tool.permission_name, recipient: recipient) { it.granted_by = by }
      end
    end

    # The decision commits first; only then does a job ring the sidecar's
    # doorbell. No network call happens inside this transaction.
    def settle_person(&decision)
      with_lock do
        raise Conflict unless answerable?
        decision.call
      end
      InvocationWakeJob.perform_later(self)
    end
end
