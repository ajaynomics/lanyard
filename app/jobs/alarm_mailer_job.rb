# One agent's own calendars and task lists, read each minute (AlarmSweepJob):
# every alarm that came due since the last read is mailed to it (AlarmMailer),
# whether it is busy or not, and the agent's watermark moves past each moment
# only once every alarm due then went. One read of an agent at a time, so a
# read still running when the next is queued drops the next.
#
# Each list is read on its own. One the server cannot answer in time holds
# back only its own alarms: it keeps the moment it is read again from
# (alarm_lists_held) and the others' alarms go, so one large or slow list
# never stops every alarm the agent has.
#
# After downtime, or a mail server that took nothing, it reads back at most a
# week, and what came due more than a few minutes ago goes in one message
# rather than one each: of a repeating alarm, its newest missed time alone.
class AlarmMailerJob < ApplicationJob
  CATCH_UP = 7.days
  LATE = 10.minutes
  TRANSIENT = [
    DurableAssistants::Caldav::Error,
    Net::SMTPError,
    IOError,
    SystemCallError,
    Timeout::Error,
    SocketError,
    OpenSSL::SSL::SSLError
  ].freeze

  limits_concurrency key: ->(agent) { agent }, duration: 5.minutes, on_conflict: :discard

  def perform(agent)
    now = Time.current
    # Its first read starts now: nothing before it was promised to it.
    return advance_watermark!(agent, now) unless agent.alarms_read_until

    # One agent whose server cannot be reached must not hold up the rest while
    # a blip passes; its watermark stays where the last mail went, and a
    # sustained outage past PollingOutage::FOR fails loudly.
    PollingOutage.new("alarm_mailer/#{agent.id}").ride_out(TRANSIENT) do
      alarms, held = read(agent, now)
      # Saved before anything is mailed, so a send that fails cannot move a held list's moment on.
      hold!(agent, agent.alarm_lists_held.merge(held))
      late, due = alarms.sort_by(&:at).partition { it.at < now - LATE }
      late = newest(late, unless_due: due)
      address = MailServer.new("agent/#{agent.id}")
      raise MailServer::Refusing.new(MailServer.install) if alarms.any? && !address.refusing? && !MailServer.install.room?
      mailed(agent, late.last.at) { deliver AlarmMailer.missed(agent, late), address } if late.any?
      due.group_by(&:at).each { |at, alarms| mailed(agent, at) { alarms.each { deliver AlarmMailer.due(agent, it), address } } }
      advance_watermark!(agent, now)
      hold!(agent, held)
    rescue MailServer::Refusing
      nil # MailServer has reported it, once for all
    end
  end

  private
    # Every own list's alarms due by `now`, each read from its own moment, and
    # the lists that could not be read, with the moment each is read again from.
    def read(agent, now)
      caldav = agent.alarm_caldav or return [ [], {} ]
      held = {}
      alarms = Agent::Alarm.own_lists(caldav).flat_map do |list|
        name = list[:list]
        since = agent.alarm_lists_held[name]&.then { Time.iso8601(it) } || agent.alarms_read_until
        Agent::Alarm.in_list(agent, caldav, list, from: [ since, now - CATCH_UP ].max, to: now)
      rescue DurableAssistants::Caldav::Error => problem
        held[name] = since.utc.iso8601(6)
        Rails.logger.error("Alarms held for agent #{agent.id} on list #{name}: #{problem.class.name} (#{problem.cause&.class&.name})")
        Rails.error.report(problem, handled: true, severity: :error, context: { agent_id: agent.id, list: name })
        []
      end
      [ alarms, held ]
    end

    # Each late alarm's newest time, the earliest first; none of one that is due again now.
    def newest(late, unless_due:)
      late.group_by(&:repeats).except(*unless_due.map(&:repeats)).map { |_, times| times.last }.sort_by(&:at)
    end

    # The watermark passes a moment only once all that fired then went, so a
    # send that fails is retried and none before it is sent again. A held
    # list's older alarm never moves it back.
    def mailed(agent, through)
      yield
      advance_watermark!(agent, through)
    end

    # Held back while the server refuses us, as all mail is (MailServer), and one an hour to an address it refuses for
    # good, whose agent's alarms alone wait. One it may have taken is reported and never mailed again.
    def deliver(mail, address)
      address.ask
      mail.deliver_now
      address.takes_mail
    rescue MailServer::NothingSent
      raise
    rescue Net::SMTPFatalError => problem
      address.refused(problem)
      raise
    rescue *Tool::SendsMailOnce::MAY_HAVE_GONE => problem
      Rails.error.report(problem, handled: true)
    end

    # This cursor is not an edit to the agent's settings. Approval cards pin updated_at.
    def advance_watermark!(agent, through)
      through = [ through, agent.alarms_read_until ].compact.max
      unless agent.update_columns(alarms_read_until: through)
        raise ActiveRecord::RecordNotSaved.new("Could not save the alarm watermark", agent)
      end
    end

    def hold!(agent, held)
      return if agent.alarm_lists_held == held
      unless agent.update_columns(alarm_lists_held: held)
        raise ActiveRecord::RecordNotSaved.new("Could not save the held alarm lists", agent)
      end
    end
end
