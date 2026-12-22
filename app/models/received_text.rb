# A text an agent has claimed, by voip.ms's id (Agent::IncomingText#helped),
# or the words of one it took (.claim_words).
class ReceivedText < ApplicationRecord
  # A carrier may hand one text over twice, each time under an id of its own:
  # voip.ms did, a second apart. The same words from
  # the same number to hers within this long, with no text of hers to that
  # number between (.answered), are one text. A person's "Yes" to two
  # questions comes after her answer to the first, so it is two.
  COPY_WINDOW = 10.seconds

  belongs_to :agent

  # The claim on these words, from this sender to this agent on its carrier, for COPY_WINDOW: nil
  # when another delivery holds it. The unique index decides between two at once; past the window
  # one update takes it again, the row it read and no other. Kept as a digest keyed with the app's
  # secret: no words or numbers, and none to be guessed from it.
  def self.claim_words(agent, received, tries: 2)
    sms_id = "#{words_from(received.from)}#{digest([ agent.carrier.name, received.to, received.body ])}"
    transaction(requires_new: true) { agent.received_texts.create!(sms_id:) }
  rescue ActiveRecord::RecordNotUnique
    held = agent.received_texts.where(sms_id:)
    if (stale = held.find_by(updated_at: ...COPY_WINDOW.ago)) &&
        held.where(id: stale.id, updated_at: stale.updated_at).update_all(updated_at: Time.current) == 1
      claim = held.find_by(id: stale.id)
    end
    # Answered or given back meanwhile, the words are free and are claimed anew: tried once more at
    # most, which finds them held again when another delivery holds them.
    claim || (claim_words(agent, received, tries: tries - 1) if tries > 1)
  end

  # The agent texted `number` (Agent#text): the same words from it after this are an answer, not a copy.
  def self.answered(agent, number)
    agent.received_texts.where("sms_id LIKE ?", "#{words_from(number)}%").delete_all
  end

  # Given back by a delivery that failed, so the retry of its id is no copy: only as it took it,
  # never a claim a later delivery took again since.
  def give_back
    self.class.where(id:, updated_at:).delete_all
  end

  def self.words_from(number) = "words:#{digest(Workspace::Contact.normalize(number) || number.to_s).first(16)}:"
  def self.digest(value) = OpenSSL::HMAC.hexdigest("SHA256", Rails.application.key_generator.generate_key("received_text/words", 32), value.to_json)
  private_class_method :words_from, :digest
end
