class Answer < ApplicationRecord
  encrypts_content :selections, :text

  belongs_to :invocation
  belongs_to :decided_by, class_name: "User"

  validate :answers_the_question

  # The answer in the person's own words: what they chose, then what they
  # wrote, as the agent and the thread read it. Never JSON.
  def to_s = [ Array(selections).join(", "), text ].compact_blank.join("\n\n")

  private
    def answers_the_question
      options = Array(invocation&.arguments&.dig("options"))
      errors.add(:selections, "must be among the options offered") unless Array(selections).all? { options.include?(it) }
      errors.add(:selections, "allow one choice") if Array(selections).size > 1 && invocation&.arguments&.dig("multiple") != true
      errors.add(:base, "Choose an option or write an answer") if Array(selections).empty? && text.blank?
    end
end
