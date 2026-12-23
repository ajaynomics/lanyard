# One message of Rails' copy of a conversation (see Conversation#sync!).
# Appended once per sidecar entry, in order, and shown as it arrives.
class Message < ApplicationRecord
  # Sealed on every write; a row from before reads as plaintext (EncryptsContent).
  encrypts :content, :thinking, :calls, :sender

  include PromptCache

  SHOWN = %w[ user assistant toolResult summary ].freeze
  # The agent's checklist (agent/steps.mjs): its calls show only in the live view, as the checklist.
  STEPS_TOOL = "update_steps".freeze
  # The masked code text (ApprovalPhoneCodeJob) is the agent's to read, so it knows a code went;
  # the person has the code itself, so no view shows it.
  AGENTS_ONLY = "sent-text:approval-code:".freeze
  # How the sidecar writes a reply's tool call into its words (entryView).
  TOOL_MARKER = /\[tool: [\w-]+\]/

  # The list sorts by the last message, so a status change does not reorder it.
  belongs_to :conversation, touch: :last_message_at
  # Who said it, as the sidecar's entry keeps it (agent/state.mjs's MessageEntry):
  # a person, or a channel's sender. A message from before (no request_id) has
  # neither, and is read from its words.
  belongs_to :author, class_name: "User", optional: true
  has_many_attached :images
  # Other files the person sent with it (Conversation::Attachments), in their original names.
  has_many_attached :files

  scope :shown, -> { where(role: SHOWN).where("messages.request_id IS NULL OR messages.request_id NOT LIKE ?", "#{AGENTS_ONLY}%").order(:entry_id, :id) }
  # A peer's message over Concourse (Conversation.received). Marked when saved,
  # so it is still found once its words are encrypted; a row from before the
  # mark is read from its words.
  scope :concourse_mail, -> {
    messages = where(role: "user")
    pattern = "[concourse mail from %"
    if connection_pool.db_config.adapter == "postgresql"
      # Match the ASCII-only folding of SQLite's LIKE.
      messages.where(<<~SQL.squish, pattern)
        concourse_mail = TRUE OR (concourse_mail IS NULL AND
          translate(content, 'ABCDEFGHIJKLMNOPQRSTUVWXYZ', 'abcdefghijklmnopqrstuvwxyz') COLLATE "C" LIKE ?)
      SQL
    else
      messages.where("concourse_mail = TRUE OR (concourse_mail IS NULL AND content LIKE ?)", pattern)
    end
  }
  # Finished replies (answer?), in SQL.
  scope :answers, -> { where(role: "assistant").where("json_array_length(messages.tool_calls) = 0") }

  # What SQL reads from its words, kept beside them for when it no longer can.
  before_save { assign_attributes(content_metadata) }

  def content_metadata = self.class.content_metadata(role, self[:content], tool_calls)

  # Words a list may show: a person's or a reply's, not only whitespace, and
  # not a reply made entirely of the markers entryView writes for its calls.
  def self.content_metadata(role, content, calls)
    words = content.to_s.delete(" \t\r\n")
    { concourse_mail: role == "user" && content.to_s.downcase.start_with?("[concourse mail from "),
      list_preview: role.in?(%w[ user assistant ]) && !words.empty? &&
        !(role == "assistant" && calls.present? && words == calls.map { |call| "[tool:#{call['name']}]" }.join) }
  end

  # A helper the agent started in the background works from the call's result, before it first reports.
  after_create_commit :helper_started, if: -> { role == "toolResult" && tool_name == "subagent" && !error }
  after_create_commit :broadcast_appended, if: :shown?
  after_create_commit :refresh_admin_views, if: :shown?
  # The lists' rows show the newest words (Conversation.with_preview), wherever the thread is open or not.
  after_create_commit -> { conversation.heard(self) }, if: -> { role.in?(%w[ user assistant ]) && content.to_s.gsub(TOOL_MARKER, "").strip.present? }

  # The message a summary shows above, given the shown messages before it in order: the person's message that starts
  # the finished turn it was recorded after. The sidecar records a summary once the reply it was made during is done,
  # so by entry it comes after that reply, and drawn there the thread would end on it. Nil when the turn before it isn't
  # finished (its last reply called a tool), so the summary stays where it was recorded.
  def self.summary_anchor_in(earlier)
    turn = earlier.reject { it.role == "toolResult" }
    reply = turn.last
    turn.reverse_each.find { it.role == "user" } if reply&.role == "assistant" && reply.tool_calls.blank?
  end

  # Markdown as the words it shows, on one line: a reply's opening for a notice.
  def self.plain_text(markdown)
    Nokogiri::HTML5.fragment(Markdown.to_html(markdown.to_s)).text.squish
  end

  # Markdown as a text: the words it shows, a line for each paragraph, list
  # item and break, a list's numbers and bullets ("- ") kept, the markup gone.
  def self.text_body(markdown)
    html = Nokogiri::HTML5.fragment(Markdown.to_html(markdown.to_s))
    html.css("ol").each do |list|
      start = (list["start"] || 1).to_i
      list.css("> li").each_with_index { |item, index| item.prepend_child(Nokogiri::XML::Text.new("#{start + index}. ", html.document)) }
    end
    html.css("ul > li").each { it.prepend_child(Nokogiri::XML::Text.new("- ", html.document)) }
    html.css("br").each { it.replace(Nokogiri::XML::Text.new("\n", html.document)) }
    html.css("p, li, h1, h2, h3, h4, h5, h6, pre, blockquote, tr").each { it.add_next_sibling(Nokogiri::XML::Text.new("\n", html.document)) }
    html.text.lines.map(&:squish).compact_blank.join("\n")
  end

  # A summary takes the thread's date with what it summarizes: the next message tells it again.
  after_create -> { conversation.update!(dated_on: nil) }, if: -> { role == "summary" }

  # The thread's date (Conversation#date_note), a typed message's time
  # (Conversation.typed_at) and the time now (Conversation.now_at) are the model's alone: no view, copy or edit shows them.
  def content = self.class.without_notices(super)
  def self.without_notices(text) = text&.delete_suffix(Computer::OLDER_IMAGE_NOTICE)&.sub(Conversation::DATE_NOTE, "")&.sub(Conversation::TYPED_AT, "")&.sub(Conversation::NOW_AT, "")&.sub(WORKFLOWS_CANCELLED, "")&.sub(HELPERS_CANCELLED, "")

  def shown? = SHOWN.include?(role) && !request_id.to_s.start_with?(AGENTS_ONLY)
  def from_person? = role == "user" && (spoken? ? author_id.present? : !incoming)

  # Who said an entry's message, as Rails' copy keeps it.
  def self.speaker(entry)
    author = entry["author"].is_a?(Hash) ? entry["author"] : {}
    { request_id: (entry["requestId"] if entry["requestId"].is_a?(String)),
      author_id: (Integer(author["userId"], exception: false) if author["userId"].is_a?(String)),
      sender: (author["sender"] if author["sender"].is_a?(String)) }
  end

  # Concourse names the task after its sender; a routine has no one behind it.
  def self.sender_named(via, from)
    case via
    when "Concourse mail" then from.split(", task ").first
    when "Routine", "Task alarm", "Helper", "Workflow", "Approval", "Question" then nil
    else from
    end
  end

  # A summary's own words, without the frame the model reads it in.
  def summary_text = content[%r{<summary>\n?(.*?)\n?</summary>}m, 1] || content

  # The person's edits to the canvas that went with their message
  # (Document.changes_for_agent): for the agent, not for the bubble.
  # Helpers the person cancelled, told with the next message
  # (Helper.cancellations_for_agent): for the agent, not for the bubble.
  # Workflows the person cancelled (Workflow::Run.cancellations_for_agent), likewise.
  WORKFLOWS_CANCELLED = %r{\n\n<workflows_cancelled>\nThe person cancelled the workflow.*\n</workflows_cancelled>\z}m
  HELPERS_CANCELLED = %r{\n\n<helpers_cancelled>\nThe person cancelled the helper.*\n</helpers_cancelled>\z}m
  DOCUMENT_CHANGES = %r{\n\n<document_changes>\nThe person changed these documents in the canvas.*\n</document_changes>\z}m
  # The files the person attached, with where each was saved
  # (Conversation::Attachments#note): for the agent; the bubble shows them as files.
  ATTACHED_FILES = %r{\n\n<attached_files>\n#{Conversation::Attachments::HEADING}\n.*\n</attached_files>\z}m

  # The words as the person sent them, without their canvas edits.
  # A message that came in through a channel (Conversation#receive), read
  # back from the note before it: who sent it, through what, and its words.
  # The model still reads the note; people see the message as its sender's.
  Incoming = Data.define(:sender, :channel, :body, :trusted) do
    # A peer agent, a helper and Campfire's bots (agents among them) write Markdown; an email or a text is plain words.
    def markdown? = channel.in?(%w[ Concourse Campfire Helper Workflow ])
  end
  CHANNELS = { "Concourse mail" => "Concourse", "Email" => "Email", "Gmail" => "Gmail", "Text" => "Text", "Voicemail" => "Voicemail", "Campfire" => "Campfire", "Telegram" => "Telegram", "Routine" => "Routine", "Task alarm" => "Task alarm", "Phone call" => "Phone call", "Helper" => "Helper", "Workflow" => "Workflow", "Approval" => "Approval", "Question" => "Question", "Page" => "Page", Workspace::AgentSetup::HANDOFF_CHANNEL => "Manager" }.freeze
  # A routine, which the person set up, comes in trusted; so does her own mail, verified as hers, which says so (ReceivedMail::OWNERS_OWN).
  RECEIVED_TRUSTED = /\A\[(Routine|Email) from ([^\n]+?)\. [^\n]*\]\n\n(.*)\z/m
  RECEIVED_UNTRUSTED = /\A\[(#{CHANNELS.keys.map { Regexp.escape(it) }.join("|")}) from ([^\n]+)\.#{Regexp.escape(Conversation::UNTRUSTED)} [^\n]*\]\n\n(.*)\z/m

  # A text the app sent for the agent (Conversation#record_sent_text): its own, under its name, by its request id alone.
  SENT_TEXT = /\A\[Text you sent to [^\n]+\]\n\n(.*)\z/m

  def incoming
    return unless role == "user" && !(spoken? && author_id)
    if request_id.to_s.start_with?("sent-text:") && (match = content.to_s.match(SENT_TEXT))
      Incoming.new(sender: sender.presence || conversation.agent.name, channel: "Text", body: match[1], trusted: true)
    elsif (match = content.to_s.match(RECEIVED_UNTRUSTED))
      via, from, body = match.captures
      Incoming.new(sender: sender_of(via, from), channel: CHANNELS[via], body: body, trusted: false)
    elsif (match = content.to_s.match(RECEIVED_TRUSTED)) && !match[0].include?(Conversation::UNTRUSTED) &&
        (match[1] == "Routine" || content.to_s.lines.first.include?(ReceivedMail::OWNERS_OWN))
      via, from, body = match.captures
      Incoming.new(sender: sender_of(via, from), channel: CHANNELS[via], body: body, trusted: true)
    end
  end

  # Reports on the Approval channel, in a self-serve owner's words (%s is the
  # agent's name), keyed by what each is about (SignInLinkReportJob, Invocation,
  # DispatchReportJob, AnswerBackReportJob, AnswerHeldBackJob, McpServerRefreshJob).
  OWNER_REPORTS = {
    /\Athe sign-in link you asked for\z/ => "%s’s sign-in link",
    /\Athe card you stopped waiting on\z/ => "%s stopped waiting",
    /\Aa message you sent earlier\z/ => "%s’s earlier message",
    /\Ayour answer texted back\z/ => "%s’s reply by text",
    /\Ayour answer held back\z/ => "%s’s reply not sent",
    /\Athe connect link you sent\z/ => "%s’s connection link"
  }.freeze

  # The chip a self-serve owner reads for one of those reports, or nil.
  def owner_report(name)
    via, from = content.to_s.match(RECEIVED_UNTRUSTED)&.captures
    OWNER_REPORTS.find { |pattern, _| pattern.match?(from.to_s) }&.last&.then { format(it, name) } if via == "Approval"
  end

  # The agent's replies that made the call with this id.
  scope :placing, ->(call_id) {
    replies = where(role: "assistant")
    if connection_pool.db_config.adapter == "postgresql"
      replies.where("CAST(messages.tool_calls AS jsonb) @> CAST(? AS jsonb)", [ { id: call_id } ].to_json)
    else
      replies.where("EXISTS (SELECT 1 FROM json_each(messages.tool_calls) WHERE json_extract(json_each.value, '$.id') = ?)", call_id)
    end
  }

  # Where a Concourse task stands, as the note before its words says
  # (ConcourseAgent#receive_in): the state an answer or a progress note names,
  # a note on a task the agent sent, or a task sent to it.
  def concourse_state
    note = content.to_s.lines.first.to_s
    note[/TASK_STATE_([A-Z_]+)/, 1]&.downcase&.tr("_", " ") || (note.include?("which you sent") ? "note" : "task")
  end

  # Mail or a text from a member of the agent's workspace, by their own address
  # or number (Conversation::AnswerBack.member?), is shown as theirs. A member's
  # text is named as theirs (Agent::IncomingText), so its number is read from
  # the note's send_text. Either may be forged, so the agent still reads it as untrusted.
  def from_member?
    return false unless (incoming = self.incoming)&.channel.in?(%w[ Email Text ])
    from = content.to_s[/\A[^\n]*use send_text to (\d+)/, 1] || incoming.sender.to_s[/<([^>]+)>\z/, 1] || incoming.sender
    (contact = Workspace::Contact.normalize(from)).present? && Conversation::AnswerBack.member?(conversation.agent.workspace, contact)
  end

  # Someone else's message, marked "Not from you": not trusted, as a routine is, and not a member's own mail or text.
  def from_someone_else? = (incoming = self.incoming).present? && !(incoming.trusted || from_member?)

  def said = from_person? ? content.to_s.sub(DOCUMENT_CHANGES, "").sub(ATTACHED_FILES, "") : content.to_s
  def document_changes? = from_person? && content.to_s.match?(DOCUMENT_CHANGES)

  # pi's skill block (Skill#invocation), read back the way its
  # parseSkillBlock does: the skill's name and what the person added.
  SKILL_BLOCK = %r{\A<skill name="([^"]+)" location="([^"]+)">\n(.*?)\n</skill>(?:\n\n(.+))?\z}m

  def skill_name = (skill_match[1] if from_person? && skill_match)
  def skill_arguments = skill_match&.[](4)&.strip.presence

  # The words as the person typed them, to recall into the composer.
  def typed
    skill_name ? [ "/skill:#{skill_name}", skill_arguments ].compact.join(" ") : said
  end


  # A finished reply, not one that called tools whose results come after it, nor an error said in her place.
  def answer? = role == "assistant" && tool_calls.empty? && !error

  # Her answer said to its end, as the sidecar marks it (agent/runtime.mjs entryView). One with no mark may have been
  # stopped or cut off, or was saved before there were marks, so it counts as unfinished; so does one with no words.
  def finished_answer? = ended_properly? && content.present?

  # The same, words or none: a routine with nothing to say ends with none.
  def ended_properly? = answer? && usage.to_h["finished"] == true

  # The ledger row behind a tool result, when the tool was one of the agent's.
  def invocation
    conversation.invocations.find_by(call_id: tool_call_id) if tool_call_id
  end

  # The call, as the reply that made it holds it, whose result this is.
  def placed_call
    return unless role == "toolResult" && tool_call_id
    conversation.messages.placing(tool_call_id).last&.tool_calls&.find { it["id"] == tool_call_id }
  end

  private
    def helper_started
      call = placed_call
      return unless call&.dig("arguments", "background") == true && (task = call.dig("arguments", "task")).present?
      Helper.started(conversation, call_id: tool_call_id, task: task)
    end

    def skill_match = (@skill_match ||= [ said.match(SKILL_BLOCK) ]).first

    # An admin with its thread open (Agent::AdminView.lasting) sees it grow.
    def refresh_admin_views
      broadcast_refresh_to conversation, :admin if Agent::AdminView.lasting.exists?(agent_id: conversation.agent_id) # tenancy-ok: one agent's openings
    end

    def broadcast_appended
      # A tool result shows in its call's place: a ledger row shows its own, and
      # a sidecar tool's (a computer's bash, a code mode script) fills in its
      # call's line, in the reply that made it. Only a result whose call is not
      # on the page is appended on its own.
      if role == "toolResult" && (invocation || (call = placed_call))
        fill_in(call) if call && !invocation
        return
      end

      if (anchor = summary_anchor)
        broadcast_before_to conversation, target: ActionView::RecordIdentifier.dom_id(anchor), partial: "messages/message", locals: { message: self }
      else
        broadcast_append_to conversation, target: "messages", partial: "messages/message", locals: { message: self }
      end
      # A call reaches Rails as soon as the reply that made it commits, often
      # before the reply is pulled here, so its card may have gone out while
      # the reply was not on the page, or just after the reply was drawn
      # without it. Sent again after the reply, it is never missed.
      conversation.invocations.where(call_id: tool_calls.pluck("id")).each(&:show) if tool_calls.any?
      # The reply is on the page now: its live copy goes in the same breath, or
      # it shows twice. A reply that calls a tool has more coming.
      conversation.clear_live(working: tool_calls.any?) if role == "assistant"
      # Not while Gmail or Calendar is still offered: the greeting and Connect stay until she connects.
      if from_person? && !Conversation::Opening.new(conversation.agent, person: author).connect_offer
        broadcast_remove_to conversation, target: ActionView::RecordIdentifier.dom_id(conversation, :empty)
      end
    end

    # Where a summary goes in live, as Conversation::Page draws it: above the finished turn it was recorded after.
    def summary_anchor
      return unless role == "summary"
      turn_start = conversation.messages.where(role: "user", entry_id: ...entry_id).maximum(:entry_id) or return
      Message.summary_anchor_in(conversation.messages.shown.where(entry_id: turn_start...entry_id).to_a)
    end

    def fill_in(call)
      # Above any frame sent before it, so a late frame cannot bring the live output back.
      Turbo::StreamsChannel.broadcast_replace_to conversation, target: Invocation.dom_target(call["id"]), attributes: { method: :morph },
        partial: "messages/tool_call", locals: { call: call, result: self,
          invocations: conversation.invocations.includes(:approval, :answer, :dispatch).for_call_roots(call["id"]).index_by(&:call_id),
          seq: (Time.current.to_f * 1000).to_i }
    end

    # Kept with the message when it came; read from its words before that.
    def sender_of(via, from) = spoken? ? sender : self.class.sender_named(via, from)

    def spoken? = request_id.present?
end
