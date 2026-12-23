# A voicemail recorded by Telnyx TeXML for an agent's number. Kept attached
# strictly to that agent (its audio blob is in no ReachableBlobs scope, as with
# OutboundCall#audio), deduplicated on both recording_sid and call_session_id so
# webhook retries and periodic sweeps never deliver the same voicemail twice.
class Voicemail < ApplicationRecord
  # The sweep tries again every ten minutes, so about an hour of failures.
  MAX_TRANSCRIPTION_ATTEMPTS = 6

  belongs_to :agent
  delegate :workspace, :conversation, to: :agent

  # Kept strictly for this voicemail's assistant, out of ReachableBlobs.
  has_one_attached :audio

  encrypts :from_number, :transcript, support_unencrypted_data: false
  self.filter_attributes += %i[ from_number transcript ]

  validates :recording_sid, presence: true, uniqueness: true, format: { with: DurableAssistants::Telnyx::Texml::ID }
  validates :call_session_id, uniqueness: true, allow_nil: true

  scope :pending_telnyx_deletion, -> { where(telnyx_deleted_at: nil) }
  scope :pending_delivery, -> { where(delivered_at: nil) }

  # True only when `recorded_at` is a real timestamp strictly after `agent`
  # received its current phone number. When in doubt (missing timestamp or no
  # assignment/creation time), returns false so older or prior-owner recordings
  # are never delivered or deleted.
  def self.eligible_for?(agent, recorded_at)
    return false unless agent && recorded_at

    cutoff = [ agent.phone_number_assigned_at, agent.created_at ].compact.max
    return false unless cutoff

    recorded_at > cutoff
  end

  # Finds an existing voicemail by either Telnyx recording_sid or call_session_id.
  def self.find_existing(recording_sid:, call_session_id: nil)
    found = find_by(recording_sid: recording_sid.to_s) if recording_sid.present? # tenancy-ok: Telnyx recording_sid is globally unique
    return found if found
    find_by(call_session_id: call_session_id.to_s) if call_session_id.present? # tenancy-ok: Telnyx call_session_id is globally unique
  end

  # Claims a voicemail strictly once across webhook retries and sweeps.
  # Returns [ voicemail, created_boolean ].
  def self.claim(agent:, recording_sid:, call_session_id: nil, call_sid: nil, from_number: nil, duration_seconds: nil, recorded_at: nil)
    existing = find_existing(recording_sid:, call_session_id:)
    return [ existing, false ] if existing

    record = transaction(requires_new: true) do
      create!(
        agent:,
        recording_sid: recording_sid.to_s,
        call_session_id: call_session_id.presence,
        call_sid: call_sid.presence,
        from_number: from_number.presence,
        duration_seconds:,
        recorded_at:
      )
    end
    [ record, true ]
  rescue ActiveRecord::RecordNotUnique
    [ find_existing(recording_sid:, call_session_id:), false ]
  end

  def audio_saved?
    audio.attached? && audio.blob&.byte_size.to_i.positive?
  end

  # Stores the MP3 locally once; returns true only when saved and non-empty.
  def keep_audio(io)
    return true if audio_saved?

    blob = ActiveStorage::Blob.create_and_upload!(
      io:,
      filename: "voicemail-#{id}.mp3",
      content_type: "audio/mpeg",
      identify: false,
      metadata: { analyzed: true }
    )
    kept = with_lock { audio.attach(blob) unless audio.attached? }
    blob.purge unless kept
    audio_saved?
  end

  def delivery_request_id = "voicemail:#{agent.id}:#{id}"

  # Whether its text is as good as it will get: written out, or every try failed.
  # One waiting for VOICE__API_KEY has used no tries, and waits however long.
  def transcription_settled?
    transcription_status.in?(%w[ completed skipped_gateway ]) || transcription_attempts >= MAX_TRANSCRIPTION_ATTEMPTS
  end

  # Tells the agent of the voicemail once, strictly untrusted, and only once its
  # text is settled: what an agent was sent never changes after
  # (Conversation::Submission), so a text written later could not be added.
  def deliver_to_agent!
    return if delivered_at? || !transcription_settled? || !agent.conversation

    # Prepared already, its send failed: it goes again by itself (Conversation::Submission.left_behind).
    request_id = delivery_request_id
    return update!(delivered_at: Time.current) if agent.conversation.submissions.exists?(request_id:)

    member = caller_member
    agent.conversation.receive(
      delivery_body,
      from: sender_label(member),
      via: "Voicemail",
      trusted: false,
      sent_at: recorded_at || created_at,
      from_person: member.present?,
      request_id:,
      answer: answer_hint
    )
    update!(delivered_at: Time.current)
  end

  private
    def caller_member
      ApprovalPhone.person_in(agent.workspace, from_number) if from_number.present?
    end

    def sender_label(member)
      member&.name || from_number.presence || "an unknown caller"
    end

    def delivery_body
      parts = []
      parts << "Length: #{duration_seconds} seconds." if duration_seconds.present?
      if transcript.present?
        parts << "Transcript:\n#{transcript}"
      elsif transcription_status == "skipped_gateway"
        gateway_kind = AiGateway.install_client?(workspace) ? "an AI gateway" : "its own AI gateway"
        parts << "The voicemail recording is saved, and voicemail text is turned off because this office uses #{gateway_kind}."
      else
        parts << "There is a saved voicemail recording, but no words could be written out from it."
      end
      parts.join("\n\n")
    end

    def answer_hint
      if from_number.present? && Workspace::Contact.normalize(from_number)
        "Ending your turn does not answer the caller (#{from_number}). Follow up only as appropriate."
      else
        "Ending your turn does not answer the caller."
      end
    end
end
