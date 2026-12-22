# Whether a message went, asked of a person once its provider can't say
# (Dispatch#needs_person_check?), and the reply read: WENT or DIDN'T. Any
# other words are not an answer.
class ApprovalText::Went
  WENT = /\A\W*went\W*\z/i
  DIDNT = /\A\W*(didn['’]?t|did\s+not)(\s+go)?\W*\z/i

  # true for WENT, false for DIDN'T, nil for anything else.
  def self.answer(message)
    if WENT.match?(message) then true
    elsif DIDNT.match?(message) then false
    end
  end

  def initialize(dispatch)
    @dispatch = dispatch
  end

  def ask
    words = @dispatch.words
    "Did #{@dispatch.agent.name}'s #{words.noun} to #{words.to} go? Check #{@dispatch.where_to_check}, then reply WENT or DIDN'T."
  end
end
