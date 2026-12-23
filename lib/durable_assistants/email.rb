require "net/imap"

module DurableAssistants
  # The install's mail settings (config/mail.yml) and the one catch-all
  # mailbox its agents' mail lands in. Rails has no IMAP ingress, so this
  # reads the box and hands each new message to Action Mailbox; Action
  # Mailbox drops a message it already has, so reading one twice is harmless.
  module Email
    # Transient IMAP failures: a server dropping the connection (BYE), timing
    # out, or unreachable for a moment. Shared by every IMAP poller and client.
    TRANSIENT = [
      Net::IMAP::ByeResponseError,
      Timeout::Error,
      SocketError,
      SystemCallError,
      OpenSSL::SSL::SSLError,
      IOError
    ].freeze

    def self.setting(key) = DurableAssistants.config(:mail, key)

    def self.domain = setting(:domain)&.downcase

    # Other addresses the install gives its agents, each a full address and
    # the email name of the agent it reaches, e.g. "help@desk.example=maya"
    # (MAIL__ALIASES, comma-separated). Mail forwarded from one to the
    # catch-all box still names only that address.
    def self.aliases
      setting(:aliases).to_s.downcase.split(",").map { it.split("=", 2).map(&:strip) }
        .select { it.size == 2 && it.all?(&:present?) }.to_h
    end

    # Agents that go by their email name alone (MAIL__BARE_NAMES, comma-separated).
    def self.bare_names = setting(:bare_names).to_s.downcase.split(",").map(&:strip).compact_blank

    # Agents have addresses and send mail only with both a domain and a way out.
    def self.configured? = domain.present? && setting(:smtp_address).present?

    def self.inbox? = configured? && setting(:imap_address).present?

    # Seconds to connect to a mail server, then to wait on any one answer from it, for every way mail leaves here. Mail's
    # own 5 is too short for the last one: a server may look over a big message for a minute or more before its yes, and
    # given up on, the mail may have gone and no one knows (Tool::SendsMailOnce). Kept under a call's
    # Invocation::RUN_LIMIT, with room for the upload before it and the look in the Sent folder after.
    SMTP_LIMITS = { open_timeout: 20, read_timeout: 120 }.freeze

    def self.smtp_settings(smtp = Rails.application.config.x.mail)
      { address: smtp[:smtp_address], port: smtp[:smtp_port], user_name: smtp[:smtp_user_name],
        password: smtp[:smtp_password], authentication: :plain, enable_starttls: true, **SMTP_LIMITS,
        **(smtp[:domain].present? ? { domain: smtp[:domain] } : {}) }
    end

    # A mailbox to read over IMAP with TLS: the install's catch-all, or an
    # agent's own (Agent::MailAccount::Inbox), whose password is read from the
    # vault for one read. Printed without its password.
    Mailbox = Data.define(:host, :port, :user_name, :password) do
      def inspect = "#<Mailbox #{user_name} at #{host}:#{port}>"
      alias_method :to_s, :inspect
    end

    def self.catch_all = Mailbox.new(host: setting(:imap_address), port: setting(:imap_port),
      user_name: setting(:imap_user_name), password: setting(:imap_password))

    # Seconds to connect and finish TLS, then to wait on any one read or
    # write, so a slow but moving download is not cut off. A send waits on
    # its mailbox twice (#219 asks its Sent folder after an answer
    # that never came; #225 files a copy there), so a server that takes the
    # connection and never answers would hold the send up for good. Ten
    # seconds is ample to connect to a working server; twenty with nothing
    # moving, before it is taken as gone. The inbox's reads keep the same.
    OPEN_TIMEOUT = 10
    READ_TIMEOUT = 20

    # Swapped in tests, which trust their own certificate authority. Empty is
    # OpenSSL's default: the server's certificate and name are checked.
    singleton_class.attr_accessor :ssl
    self.ssl = {}

    # Net::IMAP bounds only connecting and TLS (open_timeout); past that it
    # waits on its socket for ever, the greeting included. So the socket's own
    # limit (IO#timeout) is set before anything is read: a read or write that
    # outlasts it raises IO::TimeoutError, an IOError, as a dropped connection does.
    class Connection < Net::IMAP
      private
        def tcp_socket(host, port) = super.tap { it.timeout = READ_TIMEOUT }
    end

    def self.connect(mailbox) = open_connection(Connection, mailbox)

    # A box watched rather than read (MailIdler): a server holding IDLE sends
    # nothing for as long as the watcher asks, so this one waits far longer on
    # its socket than a read does. Its own limit still ends a connection the
    # network dropped without a word, one IDLE after it was due.
    IDLE_READ_TIMEOUT = 30.minutes

    class Listening < Net::IMAP
      private
        def tcp_socket(host, port) = super.tap { it.timeout = IDLE_READ_TIMEOUT }
    end

    # A connection to one folder of a box, opened read only (EXAMINE) as a
    # read is, ready to be asked to hold IDLE. Nil where the server does not
    # offer IDLE (RFC 2177): there is nothing to watch, and the minute's read
    # is all that box gets.
    def self.listen(mailbox, folder: "INBOX")
      imap = open_connection(Listening, mailbox)
      imap.login(mailbox.user_name, mailbox.password)
      if imap.capable?("IDLE")
        imap.examine(Net::IMAP.encode_utf7(folder))
        imap
      else
        imap.disconnect
        nil
      end
    rescue StandardError
      imap&.disconnect
      raise
    end

    # What a server says when the folder it is watching has taken a message:
    # one more in it, or one more it calls recent.
    ARRIVED = %w[ EXISTS RECENT ].freeze

    # Holds one IDLE on an open connection for at most `seconds`, and says
    # whether a message landed while it waited. The caller asks again, so the
    # server never drops the connection for an IDLE that outstayed its welcome
    # (RFC 2177 asks for a fresh one at least every 29 minutes).
    def self.idle(imap, seconds)
      landed = false
      imap.idle(seconds) do |response|
        next unless response.respond_to?(:name) && ARRIVED.include?(response.name.to_s)
        landed = true
        imap.idle_done
      end
      landed
    end

    # Each message the box holds above `after` (an IMAP UID), oldest first, as
    # [validity, uid, raw message]; returns [validity, uid] for where it got to.
    # A box whose UIDVALIDITY changed numbers its messages afresh, so the caller
    # keeps the two together. Such a box, or one never read, is read from the
    # start; or, given `since`, only what the server took after then, so an
    # agent's own box is not taken again from its first message. `folder` is
    # the box's folder by the server's name for it, INBOX unless said; it is
    # opened read only (EXAMINE) and its messages peeked, so nothing is marked.
    def self.fetch(after:, validity:, mailbox: catch_all, folder: "INBOX", since: nil, &message)
      imap = connect(mailbox)
      imap.login(mailbox.user_name, mailbox.password)
      imap.examine(Net::IMAP.encode_utf7(folder))
      current = imap.responses("UIDVALIDITY", &:last)
      return read(imap, current, current == validity ? after : 0, &message) if current == validity || !since
      # Taken before searching, so what arrives meanwhile is above it and read next time.
      newest = imap.responses("UIDNEXT", &:last)&.pred || imap.uid_search([ "ALL" ]).max.to_i
      # SINCE is a day in the server's own zone, so from the day before; the
      # time the server took each message decides.
      taken = imap.uid_search([ "SINCE", (since - 1.day).utc.to_date ]).sort.each_slice(200).flat_map do |slice|
        Array(imap.uid_fetch(slice, "INTERNALDATE")).select { Net::IMAP.decode_time(it.attr["INTERNALDATE"]) >= since.change(usec: 0) }.map { it.attr["UID"] }
      end
      [ current, [ newest, read(imap, current, 0, taken, &message).last ].max ]
    ensure
      imap&.disconnect
    end

    # Whether the box holds any message above `after` (or after a UIDVALIDITY
    # change), opened read only without fetching message bodies.
    def self.waiting?(after:, validity:, mailbox: catch_all, folder: "INBOX")
      imap = connect(mailbox)
      imap.login(mailbox.user_name, mailbox.password)
      imap.examine(Net::IMAP.encode_utf7(folder))
      current = imap.responses("UIDVALIDITY", &:last)
      floor = current == validity ? after : 0
      imap.uid_search([ "UID", "#{floor + 1}:*" ]).any? { it > floor }
    ensure
      imap&.disconnect
    end

    # A Sent or Drafts folder by the names mail programs give it, for a server that marks none.
    SENT = %r{\A(?:\[Gmail\]/)?Sent(?: Items| Messages| Mail)?\z}i
    DRAFTS = %r{\A(?:\[Gmail\]/)?Drafts?\z}i
    TRASH = %r{\A(?:\[Gmail\]/)?(?:Trash|Bin|Deleted (?:Items|Messages))\z}i

    # Whether the box's Sent folder holds the message with this Message-ID,
    # after a send whose answer never came (Agent::MailAccount::SentFolder).
    # The folder is the one the server marks \Sent (RFC 6154), else one named
    # as mail programs name it; opened read only (EXAMINE), and asked one
    # SEARCH: nothing is fetched, marked or kept. Nil when it has no Sent
    # folder, which says nothing either way.
    def self.sent?(mailbox, message_id)
      imap = connect(mailbox)
      imap.login(mailbox.user_name, mailbox.password)
      folder = sent_folder(imap) or return
      imap.examine(folder)
      imap.uid_search([ "HEADER", "Message-ID", "<#{message_id}>" ]).any?
    ensure
      imap&.disconnect
    end

    # Files a copy of a message the server just took in the box's Sent
    # folder, found as #sent? finds it, marked read, as a mail program does:
    # some servers file nothing sent over SMTP (Agent::MailAccount::SentFolder).
    # `raw` is the message as it was sent. The folder's name, or nil when it
    # has no Sent folder.
    def self.file_sent(mailbox, raw) = append(mailbox, raw, to: :Sent, named: SENT, flags: [ :Seen ])

    # Saves a draft in the box's Drafts folder, marked \Draft as a mail program
    # saves one, for its person to send from there (Agent::MailAccount::DraftsFolder).
    # The folder's name, or nil when it has no Drafts folder.
    def self.save_draft(mailbox, raw) = append(mailbox, raw, to: :Drafts, named: DRAFTS, flags: [ :Seen, :Draft ])

    def self.append(mailbox, raw, to:, named:, flags:)
      imap = connect(mailbox)
      imap.login(mailbox.user_name, mailbox.password)
      folder = special_folder(imap, to, named) or return
      imap.append(folder, raw, flags)
      folder
    ensure
      imap&.disconnect
    end

    def self.sent_folder(imap) = special_folder(imap, :Sent, SENT)
    def self.trash_folder(imap) = special_folder(imap, :Trash, TRASH)

    # Signed in to a box for one call of the agent's own mail tools
    # (Tool::ReadOwnMail, Tool::ChangeOwnMail), and out again whatever happens.
    def self.session(mailbox)
      imap = connect(mailbox)
      imap.login(mailbox.user_name, mailbox.password)
      yield imap
    ensure
      imap&.disconnect
    end

    # The folder the server marks for this use (RFC 6154), else one named as mail programs name it.
    def self.special_folder(imap, use, named)
      folders = Array(imap.list("", "*"))
      (folders.find { it.attr.include?(use) } || folders.find { it.name.match?(named) })&.name
    end

    def self.open_connection(client, mailbox)
      client.new(mailbox.host, port: mailbox.port, ssl: ssl, open_timeout: OPEN_TIMEOUT)
    rescue Net::OpenTimeout
      raise Net::OpenTimeout, "IMAP server timed out opening the connection.", cause: nil
    end

    # A server sometimes answers a fetch with no body, flags only, an empty
    # body, or omits a UID; ask once more before yielding nil so a flags-only
    # answer never replaces an already-fetched body or wedges callers.
    def self.read(imap, current, after, uids = imap.uid_search([ "UID", "#{after + 1}:*" ]))
      uids = uids.select { it > after }.sort
      uids.each_slice(20) do |slice|
        bodies = body_of(imap, slice)
        slice.each do |uid|
          yield current, uid, bodies[uid] || body_of(imap, [ uid ])[uid]
        end
      end
      [ current, uids.last || after ]
    end

    def self.body_of(imap, uids)
      Array(imap.uid_fetch(uids, "BODY.PEEK[]"))
        .filter_map { [ it.attr["UID"], it.attr["BODY[]"] ] if it.attr["BODY[]"].present? }
        .to_h
    end
    private_class_method :connect, :open_connection, :read, :body_of
  end
end
