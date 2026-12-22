# Whether everything still open in the thread, as the assistant had read it by `reply`, is one contact's outside the
# workspace: only then are they sent it automatically (Conversation#answer_back). Else her words
# may be about someone else's, the owner's or another contact's. Anything that can't be placed is no one's we know.
#
# Open: a message no finished answer came after, and work of hers not yet reported and answered. Only a reply with words,
# marked as ended properly, finishes anything (Message#finished_answer?); but a run woken only by her own schedule, with
# nothing to say, leaves nothing open once it ended properly. By place in the thread, never by time: a message waits
# while she is busy, and someone else's work may begin before she reads it.
class Conversation::TheirsAlone
  # How many of her replies back a finished answer is looked for, past days of quiet routines; with none found,
  # everything before counts as open.
  LOOK_BACK = 500

  # `to`: the contact, as an answer back names it: ["Text", "6045550111"].
  def initialize(conversation, to)
    @conversation, @to = conversation, to
  end

  def at?(reply) = all_theirs?(reply.entry_id) && open_calls.all? { theirs_to_begin?(it) }

  private
    # Every message open when she had read as far as `entry_id`.
    def all_theirs?(entry_id)
      replies = messages.answers.where(entry_id: ...entry_id).order(entry_id: :desc).limit(LOOK_BACK).take_while { !it.finished_answer? }
      from = messages.answers.where(entry_id: ...(replies.last&.entry_id || entry_id)).maximum(:entry_id) if replies.size < LOOK_BACK
      open = messages.where(role: "user", entry_id: from&.succ...entry_id).pluck(:entry_id, :request_id)
      sent = submissions.where(request_id: open.map { first_sent(it.last) }).index_by(&:request_id)
      open = open.map { |place, request_id| [ place, sent[first_sent(request_id)] ] }
      open = without_quiet_runs(open, replies.reverse).map(&:last)
      open.any? && open.all? { it && theirs?(it) }
    end

    # Less those of runs woken only by her own schedule, that had nothing to say and ended properly. A run's messages are
    # those between one of her `replies` and the next.
    def without_quiet_runs(open, replies)
      open.group_by { |place, _| replies.find { it.entry_id > place } }
        .reject { |reply, run| reply&.ended_properly? && run.all? { |_, submission| submission&.woken_by_own_schedule? } }
        .values.flatten(1)
    end

    def theirs?(submission)
      # Saved with the note of what was cancelled (Submission#prepare_payload), before that went only with her side's.
      return false if submission.context.values_at("helpers", "runs").any?(&:present?)
      call_id = submission.reported_call_id
      call_id ? theirs_to_begin?(call_id) : submission.answer_back&.values_at("via", "to") == @to
    end

    # Work is theirs where all she had open as she began it was. Each step looks further back, so it ends.
    def theirs_to_begin?(call_id)
      placed = messages.placing(Invocation.line_call_id(call_id) || call_id).minimum(:entry_id)
      placed.present? && all_theirs?(placed)
    end

    def open_calls
      helpers = @conversation.helpers.own
      [ *helpers.running.or(helpers.where(state: Helper::FINISHED, delivered_at: nil)).pluck(:call_id),
        *@conversation.workflow_runs.unsettled.pluck(:call_id), *open_cards, *unread_reports ].uniq
    end

    # A card waiting on its person or running; and one she stopped waiting on that has ended, until its report is saved.
    def open_cards
      cards = @conversation.invocations
      ended = cards.where(state: %w[ succeeded denied failed ], updated_at: Invocation::WAIT.ago..).where.not(handed_back_at: nil).reject(&:withdrawn?)
      told = submissions.where(request_id: ended.map { "invocation:#{it.id}" }).pluck(:request_id)
      cards.awaiting_person.where(expires_at: [ nil, Time.current.. ]).or(cards.where(state: %w[ approved running checking_gmail_reply ])).pluck(:call_id) +
        ended.reject { told.include?("invocation:#{it.id}") }.map(&:call_id)
    end

    # Reports saved, and waiting for her to read them: one given up and then taken after all is waiting too.
    def unread_reports
      waiting = submissions.where(compacted_at: nil, failed_at: nil)
        .merge(submissions.where(given_up_at: nil).or(submissions.where.not(accepted_at: nil))).select(&:reported_call_id)
      read = messages.where(request_id: waiting.map(&:request_id)).pluck(:request_id)
      waiting.reject { read.include?(it.request_id) }.map(&:reported_call_id)
    end

    def first_sent(request_id) = Conversation::Submission.first_sent(request_id)
    def messages = @conversation.messages
    def submissions = @conversation.submissions
end
