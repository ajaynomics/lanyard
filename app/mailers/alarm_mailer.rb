# An alarm on the agent's own calendar or task list, mailed to the agent's
# own address (AlarmMailerJob) from the install's do-not-reply address
# (no-reply@MAIL__DOMAIN), never its own: mail from its own address is not
# news and is dropped (AgentsMailbox, Agent::MailAccount::Inbox). It lands
# as any other mail does, untrusted, so an alarm's words grant nothing. Its
# Message-ID is the alarm's own, so the same alarm mailed twice reaches the
# thread once (ReceivedMail). HEADER carries a token the install signs for
# that agent alone: ReceivedMail knows its own alarm by it, never by a From or
# a Message-ID, which anyone may write. That alarm's turn answers no one: its
# words stay in its thread, and its owner hears only what it sends.
class AlarmMailer < ApplicationMailer
  HEADER = "X-Agent-Alarm"

  layout false
  default from: -> { AlarmMailer.from }

  def self.from = DurableAssistants::Email.domain&.then { "no-reply@#{it}" }

  # Where it reads its own mail: its address here, or its own account's
  # where that is its only address.
  def self.address_of(agent) = agent.mail_primary? ? agent.mail_account.address : agent.email_address

  def due(agent, alarm)
    message_id = "alarm.#{alarm.key}@#{domain}"
    headers["Message-ID"] = "<#{message_id}>"
    headers[HEADER] = agent.generate_token_for(:own_alarm)
    headers[Agent::OwnersReminder::HEADER] = Agent::OwnersReminder.mail_seal(message_id) if alarm.owners?
    mail(to: self.class.address_of(agent), subject: "Reminder: #{alarm.title}") { it.text { render plain: alarm.text } }
  end

  # Those that came due while nothing could read or mail them, in one message.
  # Days may have passed, so each says when it was due and to look first.
  def missed(agent, alarms)
    headers["Message-ID"] = "<alarms.#{Digest::SHA256.hexdigest(alarms.map(&:key).join).first(32)}@#{domain}>"
    headers[HEADER] = agent.generate_token_for(:own_alarm)
    body = alarms.map do
      "This reminder is late: it was due #{Conversation.stamp(it.at, agent.time_zone)}. It may already have been handled, " \
        "so check before doing the work or messaging anyone.\n\n#{it.text}"
    end.join("\n\n---\n\n")
    mail(to: self.class.address_of(agent), subject: "#{alarms.size} missed #{"reminder".pluralize(alarms.size)}") { it.text { render plain: body } }
  end

  private
    def domain = Mail::Address.new(self.class.from).domain
end
