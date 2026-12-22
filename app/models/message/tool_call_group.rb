# Collapses consecutive plain tool calls from one assistant turn or one codemode
# run into a single summary row (e.g. "Ran get issue (linear) ×8, list issues
# (linear) ×6"). Failed calls, interactive cards, helpers, and codemode runs
# themselves stay outside any collapsed group so errors and cards are never hidden.
class Message::ToolCallGroup
  Item = Data.define(:kind, :label, :state, :collapsible, :payload)

  Group = Data.define(:items) do
    def running? = items.any? { it.state == :running }
    def work? = !running?

    def title
      summary = items.map(&:label).tally.map { |label, count| count > 1 ? "#{label} ×#{count}" : label }.join(", ")
      running? ? "Running #{summary}…" : "Ran #{summary}"
    end
  end

  def self.for_turn(calls:, invocations:, results:, label_for:)
    items = calls.map do |call|
      if (invocation = invocations[call["id"]])
        invocation_item(invocation, label_for:)
      else
        tool_call_item(call, result: results[call["id"]], label_for:)
      end
    end
    group(items)
  end

  def self.for_nested(kept:, nested:, invocations:, label_for:)
    kept_ids = kept.to_set { it["callId"] }
    items = kept.map do |tool|
      if (invocation = invocations[tool["callId"]])
        invocation_item(invocation, label_for:)
      else
        live_tool_item(tool, label_for:)
      end
    end
    nested.each do |invocation|
      items << invocation_item(invocation, label_for:) unless kept_ids.include?(invocation.call_id)
    end
    group(items)
  end

  def self.group(items)
    grouped = []
    run = []
    flush = -> do
      grouped << (run.size >= 2 ? Group.new(items: run) : run.first) if run.any?
      run = []
    end

    items.each do |item|
      if item.collapsible
        run << item
      else
        flush.call
        grouped << item
      end
    end
    flush.call
    grouped
  end
  private_class_method :group

  def self.invocation_item(invocation, label_for:)
    status = invocation.trace_status
    state = case status
    when "running" then :running
    when "error" then :failed
    else :done
    end
    label = invocation.tool_name == "read_skill" ? "skill: #{invocation.arguments["name"]}" : label_for.call(invocation.tool_name, invocation.arguments)
    Item.new(kind: :invocation, label:, state:, collapsible: plain_trace?(invocation, state), payload: invocation)
  end
  private_class_method :invocation_item

  def self.plain_trace?(invocation, state)
    return false unless state.in?(%i[ done running ])
    return false if invocation.denied? || invocation.workspace.self_serve?
    return false if invocation.call_name == "pay_by_card" && invocation.payment_request
    return false if invocation.call_name == "request_phone_location"
    return false if invocation.answerable? && invocation.asks.in?(%i[ approval question sign_in ])
    return false if invocation.succeeded? && (invocation.sign_in_link || invocation.document)
    return false if invocation.dispatch&.needs_person_check? || invocation.dispatch&.closed_by_id
    return false if invocation.workflow_run || invocation.tool_enable? || invocation.missed?
    return false if invocation.failed_after_approval?
    return false if invocation.call_name == "place_call" && invocation.outbound_call

    true
  end
  private_class_method :plain_trace?

  def self.tool_call_item(call, result:, label_for:)
    state = result.nil? ? :running : (result.error ? :failed : :done)
    collapsible = state != :failed && !call["name"].in?(%w[ subagent codemode ]) && !result&.images&.attached?
    Item.new(kind: :tool_call, label: label_for.call(call["name"], call["arguments"]), state:, collapsible:, payload: call)
  end
  private_class_method :tool_call_item

  def self.live_tool_item(tool, label_for:)
    state = case tool["status"]
    when "failed" then :failed
    when "done" then :done
    else :running
    end
    Item.new(kind: :live_tool, label: label_for.call(tool["name"], tool["arguments"]), state:, collapsible: state != :failed, payload: tool)
  end
  private_class_method :live_tool_item
end
