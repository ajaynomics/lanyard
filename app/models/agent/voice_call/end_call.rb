require "base64"

# Bound to the winner of one verified SIP accept. A recorded reason is also a
# durable reservation: a timeout or crash never licenses a second hang-up.
class Agent::VoiceCall::EndCall
  REASONS = %w[ caller_request caller_goodbye ].freeze
  INSTRUCTIONS = "Use end_call with caller_request when the verified caller explicitly asks to end this call. " \
    "Use caller_goodbye only when the conversation is clearly finished and the caller has said an unmistakable goodbye. " \
    "Silence and thanks alone are not a goodbye. If the caller is still asking for help, keep listening. " \
    "The application plays your goodbye; do not say another one or call ask_agent for that request.".freeze
  TOOL = { type: "function", name: "end_call", description: INSTRUCTIONS,
    parameters: { type: "object", properties: { reason: { type: "string", enum: REASONS } },
      required: [ "reason" ], additionalProperties: false } }.freeze
  GRACE = 2 # seconds after provider mixer drain, not listener delivery
  PLAYBACK_LIMIT = 10 # a missing acknowledgement must not block ordinary requests
  REQUEST_LIMIT = 16
  FIXTURE = Rails.root.join("lib/durable_assistants/audio/phone-goodbye.pcm")

  def self.enabled_for?(agent_id, config)
    return false unless config&.enabled == true

    agent_id == Integer(config.agent_id.to_s, 10, exception: false) &&
      agent_id == Integer(config.end_call_agent_id.to_s, 10, exception: false)
  end

  def initialize(call, report:, key:)
    @call, @report, @key = call, report, key
    @agent_id, @session_id = call.agent_id, call.session_id
    @state, @farewell = :idle, Agent::VoiceCall::Farewell.new
    @requests = Set.new
  end

  def handle(event, sideband)
    @sideband ||= sideband
    return stop if !@sideband.equal?(sideband) || event["type"] == "session.closed"
    return if @state == :stopped || !same_session?(event)
    if @farewell.hear(event) && @reason == "caller_goodbye" && @state.in?(%i[ playing grace ])
      return stop
    end

    case event["type"]
    when "response.event"
      return unless @state == :idle
      reason = end_reason(DurableAssistants::Live.function_call(event))
      return unless reason && (reason == "caller_request" || @farewell.said_goodbye?)
      return unless eligible?

      @reason = reason
      play(sideband)
    when "session.output_audio.fixture.played"
      if @state == :playing && event["client_event_id"] == @play_id
        @state = :grace
        sideband.after(GRACE) { hangup }
      end
    when "error"
      error = event["error"]
      stop if @play_id && (event["client_event_id"] == @play_id ||
        (error.is_a?(Hash) && error["client_event_id"] == @play_id))
    end
  end

  def closing? = %i[ playing grace hanging_up ].include?(@state)

  private
    def same_session?(event)
      session = event["session"]
      (!event.key?("session_id") || event["session_id"] == @session_id) &&
        (!event.key?("session") || (session.is_a?(Hash) && session["id"] == @session_id))
    end

    def end_reason(item)
      return unless item && item["name"] == TOOL[:name] &&
        item["call_id"].is_a?(String) && item["call_id"].bytesize.between?(1, 128)
      return unless @requests.size < REQUEST_LIMIT && @requests.add?(item["call_id"])

      raw = item["arguments"]
      return unless raw.is_a?(String) && raw.bytesize <= 64

      args = JSON.parse(raw, max_nesting: 2, allow_duplicate_key: false)
      return unless args.is_a?(Hash) && args.keys == [ "reason" ]

      REASONS.find { |reason| reason == args["reason"] }
    rescue JSON::ParserError
      nil
    end

    def eligible?
      self.class.enabled_for?(@agent_id, DurableAssistants.config(:voice)) &&
        !@report.captured_at && @call.relay_member(@report) &&
        @call.agent_id == @agent_id && @call.session_id == @session_id && @call.end_call_reason.nil?
    rescue ActiveRecord::RecordNotFound
      false
    end

    def play(sideband)
      @play_id = SecureRandom.uuid
      @state = :playing
      sideband.write(type: "session.output_audio.fixture.play", event_id: @play_id, audio: Base64.strict_encode64(FIXTURE.binread))
      sideband.after(PLAYBACK_LIMIT) { stop if @state == :playing }
    end

    def hangup
      return unless @state == :grace
      return stop unless claim && @state == :grace

      @state = :hanging_up
      DurableAssistants::Live.hangup(@key, @session_id) do |stage|
        Rails.logger.info("Voice call #{@call.id} hangup stage=#{stage} reason=#{@reason}")
      end
    rescue DurableAssistants::Live::Error => error
      Rails.logger.warn("Voice call #{@call.id} hangup failed: #{error.class.name}")
      Rails.error.report(error, handled: true, context: { voice_call_id: @call.id })
      stop
    end

    def claim
      workspace = @call.agent&.workspace
      return false unless workspace && workspace.id == @report.workspace_id

      # Serialize the claim with edits to the bound agent and membership.
      # Never hold these locks over the provider request.
      workspace.with_lock("FOR NO KEY UPDATE") do
        agent = workspace.agents.lock("FOR NO KEY UPDATE").find(@agent_id)
        workspace.memberships.lock("FOR NO KEY UPDATE").find(@call.matched_membership_id)
        eligible? && @state == :grace &&
          agent.voice_calls.where(id: @call.id, session_id: @session_id, outcome: "accepted", end_call_reason: nil)
            .update_all(end_call_reason: @reason, updated_at: Time.current) == 1
      end
    rescue ActiveRecord::RecordNotFound
      false
    end

    def stop
      @state = :stopped
      @play_id = nil
    end
end
