# The call's raw words are never conversation entries. The workspace and actor
# are captured with the report so a moved agent cannot take the words with it.
class Agent::VoiceCall::Report < ApplicationRecord
  belongs_to :voice_call, class_name: "Agent::VoiceCall"

  serialize :diagnostics, coder: JSON
  encrypts :transcript, :summary, :diagnostics, support_unencrypted_data: false
  self.filter_attributes += %i[ transcript summary diagnostics ]

  LIMIT = 32.kilobytes
  WINDOW = 30.seconds
  SUMMARY_LIMIT = 720
  UNAVAILABLE = "Call summary unavailable.".freeze
  DIAGNOSTIC_ID = /\A[1-9][0-9]{0,15}\z/
  DIAGNOSTIC_ATTEMPT = /\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/
  DIAGNOSTIC_MAX_ID = 9_007_199_254_740_991
  DIAGNOSTIC_SNAPSHOT_LIMIT = 64
  DIAGNOSTIC_REPORT_LIMIT = 300

  attr_readonly :voice_call_id, :workspace_id, :actor_id, :matched_at_answer

  def capture(transcript, incomplete:)
    with_lock do
      next if captured_at
      update!(transcript: (transcript if own_conversation), incomplete:, captured_at: Time.current)
    end
  end

  def self.valid_diagnostic?(data, status)
    return false unless status.in?(%w[ placed done unanswered ]) && data.is_a?(Hash) && data.size <= 3 &&
      (data.keys - %w[ submissionId generations replyGeneration ]).empty? && diagnostic_id?(data["submissionId"])

    generations = data["generations"]
    return false unless generations.is_a?(Hash) && generations.size.between?(1, DIAGNOSTIC_SNAPSHOT_LIMIT)

    reply = data["replyGeneration"]
    return false if data.key?("replyGeneration") && !(status == "done" && diagnostic_id?(reply) && generations.key?(reply))

    keys = Set.new
    generations.all? do |id, attempts|
      diagnostic_id?(id) && attempts.is_a?(Hash) && (attempts.any? || id == reply) &&
        attempts.size <= DIAGNOSTIC_SNAPSHOT_LIMIT - keys.size && attempts.all? do |key, tuple|
          key.is_a?(String) && key.bytesize == 36 && key.ascii_only? && DIAGNOSTIC_ATTEMPT.match?(key) && keys.add?(key) &&
            tuple.is_a?(Array) && tuple.size == 2 && tuple.first.in?(%w[ present absent unknown ]) &&
            tuple.last.is_a?(Integer) && tuple.last.between?(1, DIAGNOSTIC_MAX_ID)
      end
    end
  end

  def self.diagnostic_id?(id)
    id.is_a?(String) && id.bytesize.between?(1, 16) && id.ascii_only? && DIAGNOSTIC_ID.match?(id) && id.to_i <= DIAGNOSTIC_MAX_ID
  end
  private_class_method :diagnostic_id?

  def record_diagnostics(polls)
    return unless has_attribute?(:diagnostics)

    with_lock do
      next unless captured_at

      original = diagnostics&.fetch("generations", nil)
      generations = original&.deep_dup || {}
      seen = generations.each_with_object({}) do |(id, generation), index|
        generation.fetch("dispatch", {}).each { |key, tuple| index[key] = [ id, tuple ] }
      end
      submissions = yield polls.keys.map(&:first).uniq
      polls.each do |(binding, polled_durable_id, data), counts|
        submission_id, durable_id = submissions[binding]
        next unless submission_id && durable_id == polled_durable_id && data["submissionId"] == submission_id

        incoming = data.fetch("generations")
        next if incoming.any? { |id, attempts| attempts.any? { |key, tuple| seen.key?(key) && seen[key] != [ id, tuple ] } }

        incoming.each do |id, attempts|
          speech = data["replyGeneration"] == id ? counts : nil
          next if attempts.empty? && !speech
          next if !generations.key?(id) && generations.size >= DIAGNOSTIC_REPORT_LIMIT

          generation = generations.fetch(id, {})
          attempts.each do |key, tuple|
            next if seen.key?(key) || seen.size >= DIAGNOSTIC_REPORT_LIMIT

            (generation["dispatch"] ||= {})[key] = tuple
            seen[key] = [ id, tuple ]
          end
          generation["speech"] ||= speech if speech
          generations[id] = generation unless generation.empty?
        end
      end
      # Keep the report's original timestamps and lifecycle.
      update_columns(diagnostics: { "generations" => generations }) if generations.present? && generations != original
    end
  end

  def publish(recover: false)
    return if posted_at || !captured_at
    if recover
      with_lock { update!(settled_at: Time.current) unless settled_at || (claimed_at && claimed_at > WINDOW.ago) }
    elsif claim
      begin
        settle(summarize)
      rescue DurableAssistants::PiDurable::Client::Error
        # Clearing claimed_at lets VoiceCallReportJob's retry_on retry summarize.
        # Each retry schedules another recovery job; duplicates are harmless because
        # the first to publish sets posted_at and later ones return early.
        with_lock { update!(claimed_at: nil) if claimed_at && !settled_at }
        raise
      end
    end
    return if posted_at || !settled_at
    return unless (conversation = own_conversation)

    conversation.admit!
    return unless own_conversation&.id == conversation.id
    result = if summary && may_summarize?(conversation)
      incomplete ? "The call was interrupted. Partial summary: #{summary}" : "Call summary: #{summary}"
    else
      UNAVAILABLE
    end
    notice = Conversation.received(result, from: Agent::VoiceCall::FROM, via: Agent::VoiceCall::VIA, answer: nil, sent_at: captured_at)
    client.post_phone_report(conversation.access, conversation.durable_id, request_id:, content: notice)
    update!(posted_at: Time.current)
    conversation.pull
  end

  private
    def request_id = "voice-call-summary:#{voice_call_id}"

    def client = DurableAssistants::PiDurable::Client.new

    def own_conversation
      call = voice_call.reload
      agent = call.agent
      agent.conversation if call.outcome == "accepted" && agent && agent.workspace_id == workspace_id && agent.user_id == actor_id
    end

    def may_summarize?(conversation)
      matched_at_answer? && !conversation.agent.paused_at && Agent::VoiceCall::Caller.current(voice_call).verified?
    end

    def claim
      with_lock do
        next false if claimed_at || settled_at
        update!(claimed_at: Time.current)
      end
    end

    def summarize
      conversation = own_conversation
      return unless conversation && may_summarize?(conversation)
      words = transcript
      return unless words.present? && words.bytesize <= LIMIT

      conversation.admit!
      return unless (current = own_conversation) && current.id == conversation.id && may_summarize?(current)
      agent = current.agent
      result = client.summarize_phone_report(current.access, current.durable_id, request_id:, transcript: words,
        model: agent.model, thinking_level: agent.running_thinking_level, claude_route: agent.claude_route)["summary"]
      return unless result.is_a?(String)
      cleaned = result.gsub(/[[:cntrl:]]/, " ").squish
      cleaned.truncate(SUMMARY_LIMIT).presence unless cleaned == words.squish
    rescue Conversation::Mismatch, ActiveRecord::Encryption::Errors::Decryption => error
      Rails.logger.warn("Voice call report #{id} not summarized: #{error.class.name}")
      Rails.error.report(error, handled: true, context: { voice_call_report_id: id })
      nil
    end

    def settle(result)
      with_lock { update!(summary: result, settled_at: Time.current) unless settled_at }
    end
end
