require "net/http"

# A mailbox of her own on the install's mail host, MXroute (docs/email.md,
# "Her own mailbox"), made once by AgentMailboxJob, for her calendar alone:
# agent-<id>@<domain>, with a password of its own and one calendar for her
# events and reminders. Her mail address stays on the catch-all, as before:
# MXroute refuses a forwarder named like a mailbox. The mailbox's login is
# her calendar login, kept encrypted in caldav_username and caldav_password;
# it is never logged or sent anywhere but the mail host.
#
# A mailbox the mail host has already is used only with its login saved
# here; its password is never read from anywhere else, nor changed.
class Agent::Mailbox
  API = "https://api.mxroute.com"
  TIMEOUT = 30 # seconds

  # Says what the mail host refused, never what was sent.
  class Error < StandardError; end

  # The mailbox is there already, and its password is not here.
  class Exists < Error; end

  def self.configured?
    %i[ server username api_key ].all? { DurableAssistants.config(:mxroute, it).present? } && DurableAssistants::Email.domain.present?
  end

  # Where MXroute keeps a mailbox's calendars.
  def self.caldav_home(address) = "https://dav.mxroute.com/#{address}/"

  attr_reader :agent

  def initialize(agent)
    @agent = agent
  end

  def address = "agent-#{agent.id}@#{DurableAssistants::Email.domain}"

  def create
    return unless self.class.configured?
    if saved_login? then agent.update!(mailbox_created_at: Time.current)
    elsif !agent.own_mailbox? then make_mailbox
    end
    agent.own_caldav.make_calendar(name: agent.name)
  end

  private
    def local_part = address.split("@").first
    def domain = address.split("@").last

    def saved_login? = !agent.own_mailbox? && agent.caldav_username == address && agent.caldav_password.present?

    def make_mailbox
      password = SecureRandom.base58(32)
      response = call(Net::HTTP::Post, "/domains/#{domain}/email-accounts", { username: local_part, password: password })
      if refused?(response)
        raise Exists, "#{address} already exists on the mail host, and its password isn't saved here." if response.body.to_s.match?(/exist/i)
        raise Error, "The mail host couldn't make the mailbox #{address} (HTTP #{response.code})."
      end
      agent.update!(caldav_username: address, caldav_password: password, mailbox_created_at: Time.current)
    end

    def call(kind, path, body)
      uri = URI("#{API}#{path}")
      request = kind.new(uri, "Accept" => "application/json", "Content-Type" => "application/json", "X-Server" => setting(:server),
        "X-Username" => setting(:username), "X-API-Key" => setting(:api_key))
      request.body = body.to_json
      Net::HTTP.start(uri.host, uri.port, nil, use_ssl: true, max_retries: 0, open_timeout: TIMEOUT, read_timeout: TIMEOUT) { it.request(request) }
    rescue IOError, SystemCallError, Timeout::Error, SocketError, OpenSSL::SSL::SSLError => problem
      raise Error, "The mail host couldn't be reached to make the mailbox #{address} (#{problem.class.name.demodulize})."
    end

    # A success with "success": false in its body is a refusal too.
    def refused?(response)
      return true unless response.is_a?(Net::HTTPSuccess)
      answer = JSON.parse(response.body.presence || "{}")
      answer.is_a?(Hash) && answer["success"] == false
    rescue JSON::ParserError
      # Pre-populate backtrace so ErrorReporter#ensure_backtrace does not re-raise and attach $! as cause.
      error = JSON::ParserError.new("Mail host response is not valid JSON")
      error.set_backtrace(caller_locations)
      Rails.error.report(error, handled: true)
      true
    end

    def setting(key) = DurableAssistants.config(:mxroute, key)
end
