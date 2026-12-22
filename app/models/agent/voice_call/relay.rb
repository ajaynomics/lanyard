# The caller's question and its spoken answer share the transcript's sideband.
# Only a current, verified workspace member may reach the agent's own thread.
class Agent::VoiceCall::Relay
  TOOL = { type: "function", name: "ask_agent",
    description: "Give the verified caller's request to the agent in its main chat, and return its reply.",
    parameters: { type: "object", properties: { question: { type: "string", description: "The caller's question or request, in their words." } },
      required: [ "question" ], additionalProperties: false } }.freeze

  ASK_INSTRUCTIONS = "call ask_agent once with the caller's words, " \
    "and return its answer as it is. If the answer is unavailable, say so plainly instead of guessing. " \
    "Never call it twice for the same request, and never say something was done unless the answer says so.".freeze

  # A caller waits in silence; past this, they hear that no answer came.
  WAIT = 20.seconds
  POLL = 0.25
  NO_ANSWER = "I couldn't get an answer in time. The request may still be under way, so don't ask again: " \
    "tell the caller the answer will come in writing.".freeze
  UNAVAILABLE = "I couldn’t ask the agent from this call. Ask in writing.".freeze
  SPOKEN = 2_000
  STAGED_DIAGNOSTIC_LIMIT = 100
  DiagnosticSubmission = Data.define(:member_id, :conversation_id, :request_id, :receipt_id)

  def self.delegation(model, end_call: false)
    requests = end_call ? "#{Agent::VoiceCall::EndCall::INSTRUCTIONS} For each other question or request" : "For each question or request"
    instructions = "You relay a phone call. #{requests}, #{ASK_INSTRUCTIONS}"
    tools = end_call ? [ TOOL, Agent::VoiceCall::EndCall::TOOL ] : [ TOOL ]
    { type: "responses", responses: { model:, instructions:, tools:, tool_choice: "auto", parallel_tool_calls: false } }
  end

  def initialize(call, report:, wait: WAIT, ending: nil)
    @call, @report, @wait, @answered, @ending = call, report, wait, Set.new, ending
    @diagnostics = {}
  end

  # The sideband replays events on attach. Answer each once without holding up the transcript.
  def handle(event, sideband)
    @ending&.handle(event, sideband)
    return if @ending&.closing?

    item = DurableAssistants::Live.function_call(event)
    return unless item
    return trace("invalid_event") unless supported?(item)
    return trace("not_current") unless current_member
    return trace("replayed_event") unless @answered.add?(item["call_id"])
    sideband.async do
      evidence = { polls: Set.new }
      output = answer(item, evidence)
      next if @ending&.closing?
      sideband.write(type: "response.item.create", item: { type: "function_call_output", call_id: item["call_id"], output: })
      next if @ending&.closing?
      sideband.write(type: "response.create").tap do
        keep_diagnostics(evidence, output)
      end
    end
  end

  # Only the drained collector can write. The live handoff keeps bounded counts in memory.
  def flush_diagnostics
    polls, @diagnostics = @diagnostics, nil
    return if polls.blank?

    @report.record_diagnostics(polls, &method(:diagnostic_submissions))
  rescue StandardError => error
    Rails.logger.warn("Voice diagnostics stage=persistence_failed")
    Rails.error.report(error, handled: true, context: { voice_call_id: @call.id })
    nil
  end

  private
    def supported?(item)
      item["name"] == TOOL[:name] && item["call_id"].is_a?(String) && item["call_id"].bytesize.between?(1, 128)
    end

    def current_member = @call.relay_member(@report)

    def trace(stage) = Rails.logger.info("Voice relay stage=#{stage}")

    def answer(item, evidence)
      receiving = false
      arguments = JSON.parse(item["arguments"].to_s)
      question = arguments["question"].strip if arguments.is_a?(Hash) && arguments["question"].is_a?(String)
      if question.blank?
        trace("invalid_arguments")
        return UNAVAILABLE
      end

      member = current_member
      conversation = @call.agent.conversation if member
      current = -> { conversation && current_member&.id == member.id && @call.agent_id == conversation.agent_id }
      unless conversation && current.call
        trace("not_current")
        return UNAVAILABLE
      end

      request_id = "call:#{@call.session_id}:#{item["call_id"]}"
      receiving = true
      trace("submission_attempted")
      receipt = conversation.receive(question, from: Agent::VoiceCall::FROM, via: Agent::VoiceCall::VIA,
        request_id:, when_busy: "reject", trusted: true, voice_call: @call, phone_current: current)
      receiving = false
      trace(receipt ? "submission_confirmed" : "submission_refused")
      return UNAVAILABLE unless receipt

      id = receipt.fetch("id")
      binding = DiagnosticSubmission.new(member.id, conversation.id, request_id, id)
      Async::Task.current.with_timeout(@wait.to_f) do
        reply(conversation, current, binding, evidence)
      end || UNAVAILABLE
    rescue Async::TimeoutError
      current&.call ? NO_ANSWER : UNAVAILABLE
    rescue JSON::ParserError
      trace("invalid_arguments")
      UNAVAILABLE
    rescue ActiveRecord::RecordNotFound, Conversation::Submission::Refused, DurableAssistants::PiDurable::Client::Error => problem
      if receiving
        unknown = problem.is_a?(DurableAssistants::PiDurable::Client::Error) && (problem.unanswered? || problem.status >= 500)
        trace(unknown ? "submission_unknown" : "submission_refused")
      end
      Rails.error.report(problem, handled: true, context: { voice_call_id: @call.id, stage: receiving ? "submission" : "reply" })
      UNAVAILABLE
    end

    def reply(conversation, current, binding, evidence)
      client = DurableAssistants::PiDurable::Client.new
      loop do
        return UNAVAILABLE unless current.call
        durable_id = conversation.durable_id
        receipt = client.phone_reply(conversation.access, durable_id, binding.receipt_id)
        status, data = receipt.values_at("status", "diagnostics")
        poll = stage_diagnostics(evidence[:polls], binding, durable_id, status, data)
        if status == "done"
          return UNAVAILABLE unless current.call

          spoken = Agent::VoiceCall::Speech.prepare(receipt["answer"]).truncate(SPOKEN, separator: /\s/).presence
          evidence[:speech_poll] = poll if spoken && poll&.last&.key?("replyGeneration")
          return spoken || UNAVAILABLE
        end
        return UNAVAILABLE if status == "unanswered"
        sleep POLL
      end
    end

    def stage_diagnostics(polls, binding, durable_id, status, data)
      return unless @diagnostics && status.in?(%w[ placed done ])
      # Leave space for the exact completed reply, not just earlier dispatches.
      reserve = status == "done" ? 0 : 1
      return if @diagnostics.size + polls.size + reserve >= STAGED_DIAGNOSTIC_LIMIT
      return unless Agent::VoiceCall::Report.valid_diagnostic?(data, status)

      [ binding, durable_id, data ].tap { polls.add(it) }
    end

    def keep_diagnostics(evidence, output)
      last, polls = evidence.values_at(:speech_poll, :polls)
      return unless @diagnostics && last && @diagnostics.size + polls.size <= STAGED_DIAGNOSTIC_LIMIT

      # Never give the collector any observations from an unfinished handoff.
      binding, durable_id, data = last
      polls.each do |poll|
        submission, polled_id, snapshot = poll
        next unless submission == binding && polled_id == durable_id && snapshot["submissionId"] == data["submissionId"]

        @diagnostics[poll] = poll == last ? { "characters" => output.length, "line_feeds" => output.count("\n") } : nil
      end
    end

    def diagnostic_submissions(bindings)
      member = current_member
      linked = @call.agent.conversation if member
      return {} unless linked&.durable_id.present?

      scoped = bindings.select { |binding| binding.member_id == member.id && binding.conversation_id == linked.id }
      submissions = linked.submissions.select(:id, :request_id, :accepted_at, :receipt, :context, :durable_id)
        .where(request_id: scoped.map(&:request_id)).index_by(&:request_id)

      scoped.index_with do |binding|
        submission = submissions[binding.request_id]
        next unless submission&.accepted_at && submission.receipt&.fetch("id", nil).eql?(binding.receipt_id) &&
          submission.phone? && submission.context["voice_call_id"] == @call.id && submission.durable_id == linked.durable_id

        [ submission.id.to_s, submission.durable_id ]
      end
    end
end
