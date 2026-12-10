# A reminder on a self-serve assistant's own list that her owner set: the
# calendar tool that wrote it ran on her own ask or on her own answer to its
# card (Tool::Calendar#save), so the item carries a seal, signed here, of
# the agent, its UID and its words. Anyone else's item carries none, and
# hers no longer counts once its words are changed by anyone. When it comes
# due, AlarmMailer signs that one mail's Message-ID too, so the turn it
# starts is known as hers (ReceivedMail#as_own_alarm) and mail to her from
# it may go without a card (Tool::SendEmail).
module Agent::OwnersReminder
  # X-AJENT-OWNERS-REMINDER, by the name icalendar reads it back under.
  PROPERTY = "x_ajent_owners_reminder"
  HEADER = "X-Agent-Owners-Reminder"

  def self.seal!(agent, item)
    item.custom_properties.delete(PROPERTY)
    item.append_custom_property(PROPERTY, verifier.generate(words(agent, item)))
  end

  def self.sealed?(agent, item) = item.custom_property(PROPERTY).any? { verifier.verified(it.to_s) == words(agent, item) }

  # The seal lasts as long as the clock reads back, as her own alarm's token does (Agent, :own_alarm).
  def self.mail_seal(message_id) = mail_verifier.generate(message_id, expires_in: 2.days)

  def self.mail?(message_id, seal) = seal.present? && mail_verifier.verified(seal) == message_id

  def self.words(agent, item) = [ agent.id, item.uid.to_s, Digest::SHA256.hexdigest("#{item.summary}\n#{item.description}") ]
  private_class_method :words

  def self.verifier = Rails.application.message_verifier("owners_reminder")
  def self.mail_verifier = Rails.application.message_verifier("owners_reminder_mail")
end
