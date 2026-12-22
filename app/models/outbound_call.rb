# A call place_call asked the voice gateway to make (Tool::PlaceCall), and
# what was said on it. The gateway rings the number, runs the call on the
# purpose the agent gave, and posts the transcript back when the call ends
# (VoiceCallTranscriptsController): one line per turn, each with who spoke
# and when, in milliseconds from the call's start. `from_number` is the line
# it went out on: the calling agent's own number, country code first (none on
# a call made before each agent called from its own).
#
# A call is only as good as its transcript. One that ends with no transcript,
# or with none of the other side's words, failed, whatever the carrier said:
# nobody was heard, or the transcript lost them. The one exception is a message
# the bridge says it left on voicemail (voicemail_left): that is the call's
# result, told without claiming anyone picked up or heard it. Either way the
# thread that asked hears what came back, once.
class OutboundCall < ApplicationRecord
  SPEAKERS = %w[ agent other ].freeze
  LINES_LIMIT = 2_000
  WORDS_LIMIT = 4_000
  RECORDING = %r{\A[\w./:-]{1,512}\z}
  # The longest call, and the gateway's transcription after it.
  WAIT = 1.hour
  NO_TRANSCRIPT = "No transcript came back from the call, so what was said is unknown.".freeze
  NO_OTHER_SIDE = "The transcript has none of the other side’s words: nobody was heard, or the transcript lost them.".freeze
  # The bridge's transcript came with recording: null, which it sends when it wrote no WAV.
  # Never a recording's file name: the thread is told only that there is none.
  NO_RECORDING = "The call bridge made no recording of this call.".freeze
  TRANSCRIPTION_FAILED = "Some of the other side’s words may be missing: the full transcript didn’t finish, so this is what was heard live.".freeze
  # The bridge left our opener on voicemail and sent voicemail_left. Never that anyone picked up or
  # heard it: voicemail's greeting comes before the recording notice, so none of its words are kept.
  VOICEMAIL_LEFT = "You left your message on voicemail. The transcript has none of the other side’s words, so whether anyone has heard it is unknown.".freeze
  # What #failure holds for a call that came back, told as it ended rather than as failed.
  NOT_FAILURES = [ TRANSCRIPTION_FAILED, VOICEMAIL_LEFT ].freeze
  # The thread's notice, in bytes, within the sidecar's 4 KB report
  # (agent/phone-reports.mjs), with room for its header.
  NOTICE_LIMIT = 3_600
  # " Part 9999 of 9999.\n\n", with room to spare: a transcript too long for one notice is told in numbered parts.
  PART_LABEL_BYTES = 32
  FROM = "the voice gateway".freeze
  VIA = "Phone call".freeze
  # A call's audio, from the call bridge (VoiceCallRecordingsController), only for a call made from this moment on:
  # the recordings from before it are never taken in. The longest call (WAIT) as an 8 kHz
  # 16-bit stereo WAV is about 115 MB.
  AUDIO_SINCE = Time.utc(2026, 12, 17, 5, 23, 11)
  AUDIO_BYTES = 128.megabytes

  # A deleted agent's calls, transcript and audio, are kept this long after it went, out of any thread, then
  # OutboundCallPurgeJob removes them.
  KEPT_AFTER_AGENT = 90.days

  # None once its agent was deleted (.keep_after): the agent's threads and cards go with it.
  belongs_to :invocation, optional: true
  validates :invocation, presence: true, unless: :agent_deleted_at?

  scope :with_agent, -> { where(agent_deleted_at: nil) }
  scope :due_for_purge, -> { where(agent_deleted_at: ...KEPT_AFTER_AGENT.ago) }
  # Not ended, and placed within WAIT, the longest call: one lost without ending counts only that long.
  scope :under_way, -> { where(ended_at: nil, created_at: WAIT.ago..) }
  has_secure_token :key, length: 24
  serialize :transcript, coder: JSON
  encrypts :purpose, :transcript, support_unencrypted_data: false
  self.filter_attributes += %i[ purpose transcript ]

  delegate :conversation, :workspace, to: :invocation

  # For its workspace's owner to hear (OutboundCalls::RecordingsController), never the thread's, the model's or the
  # sidecar's. Its blob is in no ReachableBlobs scope, so Active Storage's own links never serve it.
  has_one_attached :audio

  # Its agent going (Agent's before_destroy, in the agent's own transaction): each call it placed leaves the card that
  # placed it, which goes with the agent, and is stamped, so it is kept KEPT_AFTER_AGENT from now.
  def self.keep_after(agent)
    placed = Invocation.joins(:conversation).where(conversations: { agent_id: agent.id }) # tenancy-ok: the deleted agent's own cards
    where(invocation: placed).update_all(invocation_id: nil, agent_deleted_at: Time.current, updated_at: Time.current)
  end

  # The posted body, copied into a file a piece at a time, for what reads it more than once: a request's body may
  # not rewind (Falcon's doesn't), whatever its length said. Nil, and nothing kept, once it runs past `limit`.
  def self.copy_upload(body, limit: AUDIO_BYTES)
    file = Tempfile.new([ "call-audio", ".wav" ], binmode: true)
    copied = IO.copy_stream(body, file, limit + 1)
    return file.tap(&:rewind) if copied <= limit
    file.close!
    nil
  rescue
    file&.close!
    raise
  end

  # A WAV's own first bytes: RIFF, its size, WAVE. The file is left where it began.
  def self.wav?(io)
    head = io.read(12).to_s.b
    head.bytesize == 12 && head.start_with?("RIFF") && head.end_with?("WAVE")
  ensure
    io.rewind
  end

  # Whether the gateway's lines are a transcript: each one who spoke, when,
  # and what they said.
  def self.lines?(lines)
    lines.is_a?(Array) && lines.size <= LINES_LIMIT && lines.all? do |line|
      line.is_a?(Hash) && line.keys.sort == %w[ at speaker words ] && line["speaker"].in?(SPEAKERS) &&
        line["at"].is_a?(Integer) && line["at"] >= 0 && line["words"].is_a?(String) && line["words"].size <= WORDS_LIMIT
    end
  end

  # The call's lines, once: false for different lines or completion marker after the first.
  def record(lines, recording: nil, transcription_failed: false, voicemail_left: false)
    recorded = with_lock do
      reason = incomplete(lines, transcription_failed:, voicemail_left:)
      next transcript == lines && failure == reason if ended_at
      update!(transcript: lines, recording:, failure: reason, ended_at: Time.current)
    end
    OutboundCallReportJob.perform_later(self) if recorded
    recorded
  end

  # Nothing was dialled; the tool's own result says so, so the thread hears nothing more.
  # Its grant (max_seconds) goes back: nothing was dialled.
  def close(note)
    update!(failure: note, ended_at: Time.current, reported_at: Time.current, max_seconds: (0 if max_seconds))
  end

  # The gateway handed the call to the install's voice agent, live, so no
  # transcript will come and the thread hears nothing more: not a failure.
  def live
    update!(ended_at: Time.current, reported_at: Time.current)
  end

  # No transcript by now: the call failed.
  def give_up
    with_lock { update!(failure: NO_TRANSCRIPT, ended_at: Time.current) unless ended_at }
  end

  def failed? = failure.present? && !failure.in?(NOT_FAILURES)

  # The seconds voip.ms bills it for (config/voice.yml's outbound_billing_seconds, 6): to its transcript's last line,
  # whose `at` is milliseconds from the call's start, rounded up to whole seconds and then to a step; a step at
  # least with a transcript, and none without one.
  def billed_seconds
    last = Array(transcript).filter_map { it["at"] if it.is_a?(Hash) && it["at"].is_a?(Integer) }.max
    return 0 unless last
    step = DurableAssistants.config(:voice, :outbound_billing_seconds)
    [ ((last + 999) / 1000).ceildiv(step) * step, step ].max
  end

  # What it costs the install, in cents: the seconds it takes of the monthly minutes (#counted_seconds, so a call
  # whose transcript never came costs its whole grant, as it counts it), at its dialled number's country's rate
  # (config/voice.yml's outbound_rates).
  # A self-serve call is only ever made with one (Tool::PlaceCall::NoRate); a call with none, an ordinary workspace's
  # made before it became self-serve, is reported and counted at the highest rate, never as free.
  def cost_cents
    rates = DurableAssistants.config(:voice, :outbound_rates)
    rate = rates[self.class.country(invocation.call_arguments["number"])&.to_sym] || begin
      Rails.error.report(Tool::PlaceCall::NoRate.new, context: { outbound_call_id: id })
      rates.values.max
    end
    BigDecimal(rate.to_s) * 100 * counted_seconds / 60
  end

  # Canada's area codes (PhoneNumberOrder::Place), and the US territories, on the last line of Agent::US_CA_AREA_CODES,
  # whose calls voip.ms may price apart from the US's.
  CANADA = PhoneNumberOrder::Place::AREA_CODES.values.flatten.to_set.freeze
  US_TERRITORIES = %w[ 340 670 671 684 787 939 ].to_set.freeze

  # "CA" or "US" for a number in international form, country code first (as Tool::PlaceCall sends it), or nil:
  # another country, a US territory, a toll-free or other non-geographic +1 code, or another +1 country.
  def self.country(number)
    area = number.to_s.delete_prefix("+")[/\A1(\d{3})\d{7}\z/, 1] or return
    if CANADA.include?(area) then "CA"
    elsif Agent::US_CA_AREA_CODES.include?(area) && !US_TERRITORIES.include?(area) then "US"
    end
  end

  # What it takes of a self-serve assistant's monthly minutes (Tool::PlaceCall#granted_seconds): its billed length
  # once its transcript is in; until then, and for a call whose transcript never came, the whole grant it was given,
  # since it may still be running or may have run that long. max_seconds is one of three: nil for a call with no cap
  # (an ordinary workspace's, or one made before grants), 0 for a grant given back (nothing was dialled, #close), or
  # the seconds granted.
  def counted_seconds = transcript.present? ? billed_seconds : max_seconds.to_i

  def self.counted_seconds = all.to_a.sum(&:counted_seconds)

  # What these calls cost together, in cents.
  def self.cost_cents = includes(:invocation).to_a.sum(&:cost_cents)

  def transcription_failed? = failure == TRANSCRIPTION_FAILED

  def voicemail_left? = failure == VOICEMAIL_LEFT

  def takes_audio? = created_at >= AUDIO_SINCE

  # Keeps the bridge's WAV, once: another post, or one racing this, keeps the first and drops its own file. The file
  # is stored before the lock, so a long upload holds no row.
  def keep_audio(io)
    return if audio.attached?
    blob = ActiveStorage::Blob.create_and_upload!(io:, filename: "call-#{id}.wav", content_type: "audio/wav",
      identify: false, metadata: { analyzed: true })
    kept = with_lock { audio.attach(blob) unless audio.attached? }
    blob.purge unless kept
  end

  # Tells the thread that asked for the call how it went, once. A deleted agent's call has no thread to tell.
  def report
    return if reported_at || !ended_at || agent_deleted_at
    conversation.admit!
    client, parts = DurableAssistants::PiDurable::Client.new, notices
    # In order, each under its own id: a retry after a part failed tells the parts before it again, the same words
    # under the same id, which the thread keeps once (agent/phone-reports.mjs appendOnce).
    parts.each.with_index(1) do |part, index|
      client.post_phone_report(conversation.access, conversation.durable_id,
        request_id: parts.one? ? "outbound-call:#{id}" : "outbound-call:#{id}:#{index}",
        content: Conversation.received(part, from: FROM, via: VIA, answer: nil, sent_at: ended_at))
    end
    update!(reported_at: Time.current)
    conversation.pull
  end

  # "[01:05] Them: ..." per line, in order.
  def lines_text
    Array(transcript).reject { it["words"].blank? }.sort_by { it["at"] }.map do |line|
      "[#{clock(line["at"])}] #{line["speaker"] == "agent" ? "You" : "Them"}: #{line["words"].gsub(/[[:cntrl:]]/, " ").squish}"
    end.join("\n")
  end

  private
    # With the other side's words, a message left on voicemail is told as any call is, both sides.
    def incomplete(lines, transcription_failed: false, voicemail_left: false)
      if lines.none? { it["words"].present? } then NO_TRANSCRIPT
      elsif lines.none? { it["speaker"] == "other" && it["words"].present? } then voicemail_left ? VOICEMAIL_LEFT : NO_OTHER_SIDE
      elsif transcription_failed then TRANSCRIPTION_FAILED
      end
    end

    # The thread's notices: one, or a transcript too long for it whole, in numbered parts (Lanyard call 76, bug
    # b6cd2240: the agent can read nothing kept only on the call).
    def notices
      number = invocation.arguments["number"]
      # A transcript came back (#record) with no recording; a call given up on heard nothing from the bridge.
      unrecorded = " #{NO_RECORDING}" if !transcript.nil? && recording.nil?
      head = if failed?
        "The call to #{number} failed. #{failure}#{unrecorded}"
      elsif voicemail_left?
        "The call to #{number} ended. #{failure}#{unrecorded} Its transcript, both sides, times from the start:"
      elsif transcription_failed?
        "The call to #{number} ended.#{unrecorded} Its transcript, both sides, times from the start:\n#{failure}"
      else
        "The call to #{number} ended.#{unrecorded} Its transcript, both sides, times from the start:"
      end
      words = lines_text
      return [ head ] if words.empty?
      body = "#{head}\n\n#{words}"
      return [ body ] if body.bytesize <= NOTICE_LIMIT
      continued = "The call to #{number}, its transcript continued."
      pieces = pieces_of(words, NOTICE_LIMIT - [ head, continued ].map(&:bytesize).max - PART_LABEL_BYTES)
      pieces.map.with_index(1) { |piece, part| "#{part == 1 ? head : continued} Part #{part} of #{pieces.size}.\n\n#{piece}" }
    end

    # The transcript's lines packed into pieces of at most `room` bytes, each whole lines where one fits; a longer
    # line is cut on whole characters (truncate_bytes) and goes on in the next piece.
    def pieces_of(words, room)
      segments = words.split("\n").flat_map do |line|
        cuts = []
        while line.bytesize > room
          cut = line.truncate_bytes(room, omission: "").presence || line[0]
          cuts << cut
          line = line.delete_prefix(cut)
        end
        cuts << line
      end
      segments.each_with_object([]) do |segment, pieces|
        if pieces.last && pieces.last.bytesize + 1 + segment.bytesize <= room then pieces.last << "\n" << segment
        else pieces << segment.dup
        end
      end
    end

    def clock(ms) = format("%02d:%02d", ms / 60_000, ms / 1_000 % 60)
end
