# A mail server we send through, or our one mailbox there. While it refuses us it is tried once an hour, by whichever
# mail asks first, and mail we know didn't go is held (MailDeliveryJob), each in a place of its own, PACE apart, so
# what waited goes out slowly once it takes mail again. Kept in the cache: lost, it is only tried sooner.
class MailServer
  TURN = 1.hour
  PACE = 1.minute # MXroute takes 400 an hour from an address: far under it, just after a block
  BLIP = 5.minutes # the quick tries' length (MailDeliveryJob)

  # On an error that means the message didn't go: the session never opened, or it was answered "later".
  module NothingSent
    attr_accessor :server
  end
  # It couldn't be reached, or was busy as we connected: refusing us only once that has lasted.
  module Blip; include NothingSent; end
  # It took our name and password for wrong: that mailbox's trouble alone.
  module SignIn; include NothingSent; end
  class Refusing < IOError
    include NothingSent

    def initialize(server) = super("Nothing sent: this mail server is refusing us, or was until just now.").tap { self.server = server }
  end

  # Set while a held mail goes out, which keeps to PACE.
  thread_cattr_accessor :held

  def self.install = new(DurableAssistants.config(:mail, :smtp_address))

  def self.deliver(settings)
    server, mailbox = new(settings[:address]), new("#{settings[:address]}/#{Digest::SHA256.hexdigest(settings[:user_name].to_s).first(12)}")
    raise Refusing.new(server) if held && !server.paced?
    [ server, mailbox ].each(&:ask)
    yield.tap { [ server, mailbox ].each(&:takes_mail) }
  rescue Refusing
    raise
  rescue StandardError => error
    case error
    when SignIn
      server.takes_mail
      (error.server = mailbox).refused(error)
    when NothingSent then (error.server = server).refused(error)
    else # it let us in, so it refuses no one: what failed is this mail's own
      [ server, mailbox ].each(&:takes_mail)
      error.extend(NothingSent).server = server if error.is_a?(Net::SMTPServerBusy)
    end
    raise
  end

  # Its refusal is reported once, by the server's name alone, and again only after it has taken mail.
  def initialize(name)
    @key = "mail_server/#{name}"
    @outage = PollingOutage.new(@key, context: { mail_server: name })
  end

  def refusing? = @outage.reported?
  def ask = (raise Refusing.new(self) if refusing? && !once(:turn, TURN))

  def refused(error)
    return if error.is_a?(Blip) && Rails.cache.fetch("#{@key}/failing", expires_in: TURN) { Time.current }.after?(BLIP.ago)
    @outage.report(error)
    once(:turn, TURN)
  end

  def takes_mail
    recovered = @outage.recover
    Rails.cache.delete_multi([ "#{@key}/failing", *("#{@key}/turn" if recovered) ])
    once(:recovering, TURN) && paced? if recovered
  end

  # When a held mail is tried next: a place of its own from the server's next turn on, or in an hour with the cache down.
  def next_place(error)
    return TURN.from_now if error.is_a?(Net::SMTPServerBusy) && !error.is_a?(Blip) # this mail alone was put off
    turn = read(:turn) || Time.current.beginning_of_minute
    place = Rails.cache.increment("#{@key}/#{turn.to_i}", 1, expires_in: 2 * TURN)
    place ? turn + PACE * place : TURN.from_now
  end

  # Held mail keeps to PACE however late its place comes. An agent's alarms do for the first hour (TURN) after a block:
  # room for about 60 agents with alarms waiting. Past that the rest go together, so a bigger install needs longer.
  def paced? = once(:pace, PACE)
  def room? = !read(:recovering) || paced?

  private
    def read(name) = Rails.cache.read("#{@key}/#{name}")
    def once(name, lasts) = Rails.cache.write("#{@key}/#{name}", lasts.from_now, unless_exist: true, expires_in: lasts)
end
