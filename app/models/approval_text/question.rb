# The agent's question (Tool::AskPerson) as one text, its options numbered,
# and a reply read as the person's answer: a number picks an option, numbers
# pick several where several may be chosen, and any other words are the
# answer itself. A question allows nothing, so it has no code.
class ApprovalText::Question
  PICKS = /\A\W*\d+(\W+\d+)*\W*\z/

  def initialize(invocation)
    @invocation = invocation
  end

  def ask
    numbered = options.map.with_index(1) { |option, number| "#{number} #{option}" }.join(", ")
    [ "#{@invocation.agent.name} asks: #{question}", (" #{numbered}." if options.any?), " #{how}" ].join
  end

  # The answer's selections and text; nil for numbers that pick nothing offered.
  def answer(message)
    return { selections: [], text: message.strip } unless options.any? && PICKS.match?(message)

    picks = message.scan(/\d+/).map(&:to_i).uniq
    return unless picks.all? { it.between?(1, options.size) } && (picks.one? || multiple?)
    { selections: picks.map { options[it - 1] }, text: "" }
  end

  def again = "Reply with #{multiple? ? "numbers" : "one number"} from 1 to #{options.size}, or in words."

  private
    def question = @invocation.arguments["question"].to_s.squish
    def options = Array(@invocation.arguments["options"])
    def multiple? = @invocation.arguments["multiple"] == true

    def how
      return "Reply in words." if options.empty?
      "Reply with #{multiple? ? "numbers" : "a number"}, or in words."
    end
end
