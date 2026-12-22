require "net/http"
require "uri"

module DurableAssistants
  # iMessage, through a BlueBubbles server on the install owner's Mac
  # (docs/imessage.md). Its password opens every message on that Mac, so this
  # file is the only code that holds it, and it asks BlueBubbles for five
  # things: chats, a chat's messages, the contacts that name them, an
  # attachment by its GUID, and sending one text. BlueBubbles takes the
  # password only in the query string, so no error raised here carries a URL,
  # a response body or an exception message that could repeat one.
  module Bluebubbles
    CHATS = "/api/v1/chat/query"
    CHAT_NEW = "/api/v1/chat/new"
    MESSAGES = "/api/v1/message/query"
    CONTACTS = "/api/v1/contact"
    SEND = "/api/v1/message/text"
    ATTACHMENT = "/api/v1/attachment/%s"
    DOWNLOAD = "/api/v1/attachment/%s/download"
    PATHS = [ CHATS, CHAT_NEW, MESSAGES, CONTACTS, SEND, ATTACHMENT, DOWNLOAD ].freeze
    # An attachment's GUID as Messages makes it: a UUID, after "at_<n>_" for
    # one sent from the Mac. Only such a GUID goes into a path, never a file's.
    ATTACHMENT_GUID = /\A(at_\d+_)?\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/
    # Photo types BlueBubbles' download turns into a JPEG.
    AS_JPEG = %w[ image/heic image/heif ].freeze
    TIMEOUT = 15 # seconds for a read
    SEND_TIMEOUT = 60 # BlueBubbles answers a send once the message is in the Mac's database
    FILE_TIMEOUT = 60 # each read of an attachment's bytes, from a Mac at home
    FAILURES = [ Timeout::Error, SocketError, SystemCallError, IOError, OpenSSL::SSL::SSLError, Net::HTTPBadResponse ].freeze
    LABELS = 30.days # how long a chat's name is kept for the approval card

    class Error < StandardError; end
    # A send whose outcome nobody knows: it may have gone. Never sent again.
    class Unknown < Error; end
    # A send Messages refused before anything went: the chat couldn't be found.
    class NotSent < Error; end
    class PrivateApiOff < NotSent; end

    # AppleScript's errors from finding the chat, which come before Messages
    # sends anything. BlueBubbles 1.9.9 (server/api/apple/actions.ts) tries the
    # chat, then a fallback that finds the address, and reports only the
    # fallback's error. The first try could only have gone and still failed by
    # timing out, which takes AppleScript two minutes, longer than SEND_TIMEOUT:
    # an answer that reaches us came before that. Anything else stays Unknown.
    UNSENT = { "-1728" => "Messages has no such chat", "-1719" => "Messages has no such chat",
               "-1700" => "Messages can't send to that chat's address" }.freeze

    def self.setting(key) = DurableAssistants.config(:bluebubbles, key).presence

    def self.configured? = setting(:url).present? && setting(:password).present?

    # Chats, most recent first, each with its name and the people in it; those
    # whose name, number or address contains `query` when one is given.
    def self.chats(query = nil)
      book = contacts
      rows = Array(request(CHATS, { limit: 1000, offset: 0, sort: "lastmessage", with: %w[ participants lastMessage ] })["data"])
      rows.sort_by! { |row| [ -row.dig("lastMessage", "dateCreated").to_i, row["guid"].to_s ] }
      chats = rows.map do |row|
        people = Array(row["participants"]).filter_map { it["address"] }
        chat = { guid: row["guid"], name: row["displayName"].presence || people.map { book.fetch(key(it), it) }.join(", ").presence || row["chatIdentifier"],
                 group: row["guid"].to_s.include?(";+;"), participants: people.map { named(it, book) },
                 last_at: time(row.dig("lastMessage", "dateCreated")) }
        Rails.cache.write(label_key(chat[:guid]), chat.slice(:name, :participants), expires_in: LABELS)
        chat
      end
      return chats if query.blank?
      words, digits = query.downcase, key(query)
      chats.select { |chat| [ chat[:name], *chat[:participants] ].any? { it.to_s.downcase.include?(words) || (digits.match?(/\A\d{7,}\z/) && key(it).end_with?(digits)) } }
    end

    def self.chat(guid) = chats.find { it[:guid] == guid }

    # One chat's messages, newest first: text, who sent it, when, each
    # attachment's GUID, name and type, and whether it was delivered. Reactions and system lines are left out.
    def self.messages(guid, limit:, offset: 0, after: nil)
      book = contacts
      answer = request(MESSAGES, { chatGuid: guid, limit: limit, offset: offset, sort: "DESC", with: %w[ handle attachment ], after: (after.to_i * 1000 if after) }.compact)
      rows = Array(answer["data"]).reject { it["associatedMessageType"].present? || it["isSystemMessage"] }.map do |row|
        { guid: row["guid"], from_me: row["isFromMe"] == true, from: (named(row.dig("handle", "address"), book) unless row["isFromMe"]),
          at: time(row["dateCreated"]), text: row["text"].to_s.strip, attachments: Array(row["attachments"]).filter_map { attachment_row(it) if it["guid"].present? },
          delivered: row["isDelivered"] == true || row["dateDelivered"].present?, error: row["error"].to_i }
      end
      { messages: rows, total: answer.dig("metadata", "total").to_i }
    end

    # An attachment's GUID, name, type and size in bytes.
    def self.attachment(guid)
      row = request(ATTACHMENT, guid: guid)["data"]
      raise Error, "BlueBubbles has no attachment #{guid}" unless row.is_a?(Hash)
      found = attachment_row(row).merge(guid: guid, size: row["totalBytes"].to_i)
      return found unless AS_JPEG.include?(found[:type].to_s.downcase)
      found.merge(name: "#{File.basename(found[:name].to_s, ".*").presence || "photo"}.jpg", type: "image/jpeg")
    end

    # An attachment's bytes, of any size, as BlueBubbles serves them, in a
    # Tempfile written as they arrive: a HEIC photo comes as a JPEG of the same
    # size and orientation, which an agent's read can show (AS_JPEG).
    def self.attachment_file(guid)
      uri = url(DOWNLOAD, guid: guid)
      file = Tempfile.new("bluebubbles", binmode: true)
      Net::HTTP.start(uri.host, uri.port, nil, use_ssl: uri.scheme == "https", open_timeout: TIMEOUT, read_timeout: FILE_TIMEOUT) do |http|
        http.request(Net::HTTP::Get.new(uri)) do |response|
          raise Error, "BlueBubbles answered HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)
          response.read_body { file.write(it) }
        end
      end
      file.tap(&:flush).tap(&:rewind)
    rescue *FAILURES => error
      file&.close!
      raise Error, "BlueBubbles didn't answer (#{error.class.name.demodulize})"
    rescue Error
      file&.close!
      raise
    end

    # One text into a chat. BlueBubbles answers with the message once it is in
    # the Mac's database; anything short of that is Unknown, never a failure.
    def self.send_text(guid, text)
      message = request(SEND, { chatGuid: guid, tempGuid: "agent-#{SecureRandom.uuid}", message: text, method: "apple-script" }, sending: true)["data"]
      raise Unknown, "BlueBubbles didn't confirm the message" unless message.is_a?(Hash) && message["guid"].present?
      raise Error, "iMessage refused it (error #{message["error"]})" if message["error"].to_i.nonzero?
      { guid: message["guid"], delivered: message["isDelivered"] == true }
    end

    # Start a 1:1 chat via AppleScript without Private API (chatInterface.ts:220-333).
    def self.create_chat(handle, text, service: "iMessage")
      raise ArgumentError, "unsupported service #{service}" unless %w[ iMessage SMS ].include?(service)
      data = request(CHAT_NEW, { addresses: [ handle ], message: text, method: "apple-script", service: service, tempGuid: "agent-#{SecureRandom.uuid}" }, sending: true)["data"]
      msg = Array(data.is_a?(Hash) ? data["messages"] : nil).first
      raise Unknown, "BlueBubbles didn't confirm the message" unless msg.is_a?(Hash) && msg["guid"].present?
      raise Error, "iMessage refused it (error #{msg["error"]})" if msg["error"].to_i.nonzero?
      { chat_guid: data["guid"].presence, guid: msg["guid"], delivered: msg["isDelivered"] == true }
    end

    # The chat's name and people as last listed, for the person approving a
    # send. A one-to-one chat's GUID names its number or address itself; a
    # group never listed is only its GUID, and says so.
    def self.label(guid)
      Rails.cache.read(label_key(guid)) ||
        { name: guid.to_s.include?(";+;") ? "a group chat not looked up (#{guid})" : guid.to_s.split(";").last, participants: [] }
    end

    def self.contacts
      Rails.cache.fetch("bluebubbles/contacts", expires_in: 10.minutes) do
        Array(request(CONTACTS)["data"]).each_with_object({}) do |contact, book|
          name = contact["displayName"].presence || [ contact["firstName"], contact["lastName"] ].compact.join(" ").presence || contact["nickname"].presence
          next unless name
          (Array(contact["phoneNumbers"]) + Array(contact["emails"])).each do |handle|
            address = handle.is_a?(Hash) ? handle["address"] : handle
            book[key(address)] ||= name.strip if address.present?
          end
        end
      end
    end
    private_class_method :contacts

    # A number's last ten digits, or an address in lower case: how the Mac's
    # contacts and its chats name the same person.
    def self.key(address)
      address = address.to_s.strip.downcase
      return address if address.include?("@")
      digits = address.gsub(/\D/, "")
      digits.present? ? digits.last(10) : address
    end
    private_class_method :key

    def self.named(address, book)
      name = book[key(address)]
      name ? "#{name} <#{address}>" : address
    end
    private_class_method :named

    def self.attachment_row(row) = { guid: row["guid"], name: row["transferName"], type: row["mimeType"] }.compact
    private_class_method :attachment_row

    def self.time(milliseconds) = (Time.at(milliseconds.to_i / 1000.0).utc.iso8601 if milliseconds.to_i.positive?)
    private_class_method :time

    def self.label_key(guid) = "bluebubbles/chat/#{Digest::SHA256.hexdigest(guid.to_s)}"
    private_class_method :label_key

    # Why Messages refused a send before anything went, or nil when that isn't
    # certain. BlueBubbles' error is {"message": "Message Send Error",
    # "error": {"message": "Command failed: osascript … execution error: … (-1700)"}}.
    def self.unsent(answer)
      return unless answer.is_a?(Hash) && answer["message"] == "Message Send Error"
      text = answer.dig("error", "message")
      return unless text.is_a?(String) && !text.match?(/timed out|-1712/i)
      UNSENT[text.scan(/execution error: .*?\((-\d+)\)/).flatten.last]
    end
    private_class_method :unsent

    # The address of one of PATHS, an attachment's with its GUID, and the password.
    def self.url(path, guid: nil, **query)
      raise ArgumentError, "BlueBubbles #{path} is not something this app asks for" unless PATHS.include?(path)
      if path.include?("%s")
        raise Error, "#{guid.to_s.truncate(100)} is not an attachment's GUID" unless guid.to_s.match?(ATTACHMENT_GUID)
        path = format(path, guid)
      end
      uri = URI.join(setting(:url).to_s.chomp("/") + "/", path.delete_prefix("/"))
      uri.query = URI.encode_www_form(password: setting(:password), **query)
      uri
    end
    private_class_method :url

    def self.request(path, body = nil, sending: false, guid: nil)
      raise ArgumentError, "only a send may send" if [ SEND, CHAT_NEW ].include?(path) != sending
      uri = url(path, guid: guid)
      http = body ? Net::HTTP::Post.new(uri, "Content-Type" => "application/json") : Net::HTTP::Get.new(uri)
      http.body = body.to_json if body
      timeout = sending ? SEND_TIMEOUT : TIMEOUT
      response = Net::HTTP.start(uri.host, uri.port, nil, use_ssl: uri.scheme == "https", open_timeout: TIMEOUT, read_timeout: timeout) { it.request(http) }
      answer = begin
        JSON.parse(response.body.to_s)
      rescue JSON::ParserError
        Rails.error.report(JSON::ParserError.new("BlueBubbles response is not valid JSON"), handled: true)
        nil
      end
      return answer if response.is_a?(Net::HTTPSuccess) && answer.is_a?(Hash)
      raise PrivateApiOff, "BlueBubbles Private API is not enabled or connected on this Mac" if sending && answer.is_a?(Hash) && [ answer.dig("error", "message"), answer["message"] ].any? { it.is_a?(String) && it.match?(/private api/i) }
      raise NotSent, unsent(answer) if sending && unsent(answer)
      # A refused send may still have gone: BlueBubbles answers 500 when it
      # sent but didn't see the message land.
      raise (sending && !response.is_a?(Net::HTTPClientError) ? Unknown : Error), "BlueBubbles answered HTTP #{response.code}"
    rescue *FAILURES => error
      raise (sending ? Unknown : Error), "BlueBubbles didn't answer (#{error.class.name.demodulize})"
    end
    private_class_method :request
  end
end
