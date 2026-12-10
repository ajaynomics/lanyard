# The delegate judges whether the conversation is finished; a recent caller
# fragment must also contain an unambiguous farewell. A transcript fragment
# is not a complete turn or proof that either person heard anything.
class Agent::VoiceCall::Farewell
  TEXT_LIMIT = 160
  GOODBYE = /\A(?:(?:thanks|thank you|that['’]s all)[.,! ]+)*(?:goodbye|good bye|bye(?:-bye| for now)?|see you later|talk to you later)[.!]*\z/i

  def initialize
    @text, @latest_end = "", -1
  end

  def hear(event)
    case event["type"]
    when "session.output_transcript.delta"
      @next_turn = true
      false
    when "session.input_transcript.delta"
      receive(event)
    end
  end

  def said_goodbye? = GOODBYE.match?(@text&.squish.to_s)

  private
    def receive(event)
      delta, started, ended = event.values_at("delta", "start_ms", "end_ms")
      return false unless started.is_a?(Integer) && started >= 0 && ended.is_a?(Integer) && ended > started
      return false unless ended > @latest_end && delta.is_a?(String) && delta.present?

      @latest_end = ended
      @text = "" if @next_turn
      @next_turn = false
      # Don't retain the tail of a long quote as if it were a standalone goodbye.
      @text = if @text && @text.bytesize + delta.bytesize <= TEXT_LIMIT
        @text + delta
      end
      true
    end
end
