# A call place_call asked the voice gateway to make (Tool::PlaceCall), and
# what was said on it. The gateway rings the number, runs the call on the
# purpose the agent gave, and posts the transcript back when the call ends
# (VoiceCallTranscriptsController): one line per turn, each with who spoke
# and when, in milliseconds from the call's start.
#
# A call is only as good as its transcript. One that ends with no transcript,
# or with none of the other side's words, failed, whatever the carrier said:
# nobody was heard, or the transcript lost them. Either way the thread that
# asked hears what came back, once.
class OutboundCall < ApplicationRecord
  SPEAKERS = %w[ agent other ].freeze
  LINES_LIMIT = 2_000
  WORDS_LIMIT = 4_000
  RECORDING = %r{\A[\w./:-]{1,512}\z}
  # The longest call, and the gateway's transcription after it.
  WAIT = 1.hour
  NO_TRANSCRIPT = "No transcript came back from the call, so what was said is unknown.".freeze
  NO_OTHER_SIDE = "The transcript has none of the other side's words: nobody was heard, or the transcript lost them.".freeze
  # The thread's notice, in bytes, within the sidecar's 4 KB report
  # (agent/phone-reports.mjs), with room for its header.
  NOTICE_LIMIT = 3_600
  FROM = "the voice gateway".freeze
  VIA = "Phone call".freeze

  belongs_to :invocation
  has_secure_token :key, length: 24
  serialize :transcript, coder: JSON
  encrypts :purpose, :transcript, support_unencrypted_data: false
  self.filter_attributes += %i[ purpose transcript ]

  delegate :conversation, to: :invocation

  # Whether the gateway's lines are a transcript: each one who spoke, when,
  # and what they said.
  def self.lines?(lines)
    lines.is_a?(Array) && lines.size <= LINES_LIMIT && lines.all? do |line|
      line.is_a?(Hash) && line.keys.sort == %w[ at speaker words ] && line["speaker"].in?(SPEAKERS) &&
        line["at"].is_a?(Integer) && line["at"] >= 0 && line["words"].is_a?(String) && line["words"].size <= WORDS_LIMIT
    end
  end

  # The call's lines, once: false for different lines after the first.
  def record(lines, recording: nil)
    recorded = with_lock do
      next transcript == lines if ended_at
      update!(transcript: lines, recording:, failure: incomplete(lines), ended_at: Time.current)
    end
    OutboundCallReportJob.perform_later(self) if recorded
    recorded
  end

  # Nothing was dialled; the tool's own result says so, so the thread hears nothing more.
  def close(note)
    update!(failure: note, ended_at: Time.current, reported_at: Time.current)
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

  def failed? = failure.present?

  # Tells the thread that asked for the call how it went, once.
  def report
    return if reported_at || !ended_at
    conversation.admit!
    DurableAssistants::PiDurable::Client.new.post_phone_report(conversation.access, conversation.durable_id, request_id: "outbound-call:#{id}",
      content: Conversation.received(notice, from: FROM, via: VIA, answer: nil, sent_at: ended_at))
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
    def incomplete(lines)
      if lines.none? { it["words"].present? } then NO_TRANSCRIPT
      elsif lines.none? { it["speaker"] == "other" && it["words"].present? } then NO_OTHER_SIDE
      end
    end

    def notice
      number = invocation.arguments["number"]
      head = failed? ? "The call to #{number} failed. #{failure}" : "The call to #{number} ended. Its transcript, both sides, times from the start:"
      words = lines_text
      return head if words.empty?
      body = "#{head}\n\n#{words}"
      return body if body.bytesize <= NOTICE_LIMIT
      "#{body.truncate_bytes(NOTICE_LIMIT - 60, omission: "")}\n(cut here; the whole transcript is kept with the call)"
    end

    def clock(ms) = format("%02d:%02d", ms / 60_000, ms / 1_000 % 60)
end
