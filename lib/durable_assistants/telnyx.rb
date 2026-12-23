require "ed25519"
require "net/http"

module DurableAssistants
  # Texts through Telnyx (docs/phone.md), beside voip.ms: sent from a number in
  # the install's Telnyx pool (Agent#carrier) with its API key, in the
  # Authorization header alone, and read from the events Telnyx signs with its
  # ed25519 key.
  module Telnyx
    MESSAGES = URI("https://api.telnyx.com/v2/messages")
    API = "https://api.telnyx.com/v2".freeze
    TIMEOUT = 15 # seconds to connect, and to answer a lookup
    SEND_TIMEOUT = 45
    PART_GAP = 5
    # Telnyx's most for one text's words (developers.telnyx.com, Send a message).
    TEXT_LIMIT = 1600
    TOO_LONG = "That text is too long to send. Shorten it and try again.".freeze
    NO_KEY = "No Telnyx API key is configured. No request was sent.".freeze
    NO_CAMPAIGN = "No Telnyx 10DLC campaign is configured (TELNYX__CAMPAIGN_ID). No request was sent.".freeze
    CHECK = "Check Telnyx's message log before any manual resend.".freeze
    # Telnyx's id for a text it took (a UUID); anything else is never put in a URL.
    ID = /\A[A-Za-z0-9-]{1,64}\z/
    TRANSPORT_ERRORS = [ Timeout::Error, SocketError, SystemCallError, IOError, OpenSSL::SSL::SSLError,
                         Net::ProtocolError, Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Zlib::Error ].freeze
    TIMEOUTS = { Net::OpenTimeout => :connect_timeout, Net::ReadTimeout => :read_timeout, Net::WriteTimeout => :write_timeout }.freeze
    private_constant :TRANSPORT_ERRORS, :TIMEOUTS

    # Telnyx signs "<timestamp>|<body>"; an older event is a replay.
    TOLERANCE = 5.minutes

    # A text event, as the app's ten-digit numbers. `answered` is Telnyx's
    # autoresponse_type (STOP, START, HELP) when Telnyx answered the text itself, else nil.
    # `status` and `error_code` carry delivery report details on message.finalized events.
    Event = Data.define(:type, :id, :from, :to, :text, :answered, :status, :error_code)

    # The event in `body` when Telnyx's key signed it within TOLERANCE; else nil.
    def self.verified_event(body, signature:, timestamp:)
      return unless signature.present? && (Time.current.to_i - timestamp.to_i).abs <= TOLERANCE
      verify_key.verify(Base64.strict_decode64(signature), "#{timestamp}|#{body}")

      json = JSON.parse(body)
      payload = at(json, "data", "payload")
      recipient = Array(at(payload, "to")).first
      status = at(recipient, "status").then { it.to_s.presence if it.is_a?(String) }
      error_code = Array(at(payload, "errors")).first.then { it.is_a?(Hash) ? it["code"].to_s : "" }
        .then { it if it.match?(/\A[A-Za-z0-9_]{1,40}\z/) }
      Event.new(type: at(json, "data", "event_type"), id: at(payload, "id"), text: at(payload, "text"),
        from: local(at(payload, "from", "phone_number")), to: local(at(recipient, "phone_number")),
        answered: at(payload, "autoresponse_type").then { it.to_s.presence if it.is_a?(String) },
        status:, error_code:)
    rescue Ed25519::VerifyError, ArgumentError, JSON::ParserError
      nil
    end

    # The install's Telnyx numbers (TELNYX__POOL), as ten digits: an agent on
    # one texts through Telnyx (Agent#carrier), and a new agent takes a spare
    # one before voip.ms's pool (Agent::PhonePool). Anything else is left out.
    def self.pool = Array(DurableAssistants.config(:telnyx, :pool, default: [])).filter_map { ten(it) }.uniq

    # Whether new self-serve agents must never fall back to voip.ms spares/ordering (TELNYX__ONLY).
    def self.only? = DurableAssistants.config(:telnyx, :only) == true

    # Whether its agents are told they can't text yet (TELNYX__TEXTS_OFF, Agent#texts_held?).
    def self.texts_off? = DurableAssistants.config(:telnyx, :texts_off) == true

    # Whether `number`, ten digits or +1, is one of the pool's.
    def self.number?(number) = (digits = ten(number)).present? && pool.include?(digits)

    def self.configured?(_account = nil) = setting(:api_key).present?

    # Its numbers place no calls yet: there is no Telnyx voice trunk (Tool::PlaceCall refuses them).
    def self.calls?(_account = nil) = false

    # Telnyx answers the opt-out and opt-in words itself, blocking or unblocking the
    # sender, and marks the event it posts (autoresponse_type STOP or START;
    # developers.telnyx.com, Advanced Opt-In/Out Management). The app only records them.
    def self.answers_opt_outs? = true

    # As Voipms.send_text: each item of `body` one text, PART_GAP apart, each
    # tried again while refused, up to `tries`. Returns Telnyx's id for the last.
    def self.send_text(from:, to:, body:, account: nil, tries: 1)
      first, *later = all = Array(body).map(&:to_s)
      raise Carrier::Error.new(TOO_LONG, reason: :too_long), cause: nil unless all.all? { it.length <= TEXT_LIMIT }
      key = setting(:api_key) or raise Carrier::Error.new(NO_KEY, reason: :credentials_missing), cause: nil

      id = send_part_tried(from:, to:, body: first, key:, tries:)
      later.each.with_index(2) do |part, number|
        pause(PART_GAP)
        id = send_part_tried(from:, to:, body: part, key:, tries:)
      rescue Carrier::Error => error
        raise error.after_sent(number - 1), cause: nil
      end
      id
    end

    # Telnyx's id for a text it took, as it lists it by that id
    # (GET /v2/messages/:id); nil when it lists none. Telnyx can't find a text
    # by its words, so one with no id (its answer lost) can't be asked about
    # (reason :unaskable). A Carrier::Error when Telnyx can't be asked, which
    # says nothing either way.
    def self.sent_id(from:, to:, body:, since:, provider_id: nil, account: nil)
      id = provider_id.to_s
      raise Carrier::Error.new("Telnyx can look a text up only by its id, and this one has none. #{CHECK}", reason: :unaskable), cause: nil unless id.match?(ID)
      key = setting(:api_key) or raise Carrier::Error.new(NO_KEY, reason: :credentials_missing), cause: nil

      uri = URI("#{MESSAGES}/#{id}")
      get = Net::HTTP::Get.new(uri, "Authorization" => "Bearer #{key}")
      response = Net::HTTP.start(uri.host, uri.port, nil, use_ssl: true, open_timeout: TIMEOUT, read_timeout: TIMEOUT, max_retries: 0) { it.request(get) }
      code = response.code.to_i
      return if code == 404
      raise Carrier::Error.new("Telnyx returned HTTP #{code} looking up a text. #{CHECK}", reason: :server_error, http_code: code), cause: nil if code >= 500

      json = parse(response.body)
      raise refusal(code, json, key), cause: nil if json.is_a?(Hash) && !response.is_a?(Net::HTTPSuccess)
      status = at(Array(at(json, "data", "to")).first, "status").to_s
      return if status.in?(%w[ delivery_failed sending_failed ])
      found = at(json, "data", "id")
      return found if found.is_a?(String) && found.present?
      raise Carrier::Error.new("Telnyx returned an unreadable response.", reason: :unreadable_response, http_code: code), cause: nil
    rescue *TRANSPORT_ERRORS => problem
      raise Carrier::Error.new("Could not reach Telnyx to look up a text.", reason: TIMEOUTS[problem.class] || :uncertain_transport,
        source_class: problem.class), cause: nil
    end

    def self.send_part_tried(from:, to:, body:, key:, tries:)
      send_part(from:, to:, body:, key:)
    rescue Carrier::Error => error
      raise unless error.reason == :refused && (tries -= 1).positive?
      pause(PART_GAP)
      retry
    end

    # A messaging profile of the number's own (telnyx:profiles), so a STOP to it
    # blocks it alone: made with Telnyx's AI opt-out detection off, so only the
    # filed words block (Telnyx case #1044416), its events sent to the app, and
    # The stop and start replies per country (Agent::IncomingText::TELNYX_RULES).
    # The number is moved onto it without touching 10DLC campaign attachment, so
    # numbers can be profiled and assigned before carrier approval; telnyx:register
    # attaches them to TELNYX__CAMPAIGN_ID separately (register_on_campaign).
    # Returns the profile's id. A Carrier::Error for any step Telnyx refused;
    # past the profile's making, it names the profile left behind.
    #   developers.telnyx.com/api-reference/profiles/create-a-messaging-profile
    #   developers.telnyx.com/api-reference/messaging/update-a-messaging-phone-number
    #   developers.telnyx.com/docs/messaging/messages/advanced-opt-in-out
    #   developers.telnyx.com/api-reference/phone-number-campaigns/create-new-phone-number-campaign
    def self.give_profile(number)
      key = setting(:api_key) or raise Carrier::Error.new(NO_KEY, reason: :credentials_missing), cause: nil
      phone = e164(number)
      app = DurableAssistants.config(:app, :url).presence or raise Carrier::Error.new("Set APP__URL first. No request was sent."), cause: nil
      made = api(:post, "messaging_profiles", key, name: "#{DurableAssistants.config(:app, :name)} #{phone}",
        whitelisted_destinations: %w[ US CA ], webhook_url: URI.join(app.to_s, "/telnyx/texts").to_s,
        features: { ai_opt_out_detection_enabled: false })
      profile = record(made)&.dig("id")
      raise Carrier::Error.new("Telnyx returned an unreadable response.", reason: :unreadable_response), cause: nil unless profile.is_a?(String) && profile.match?(ID)

      begin
        Agent::IncomingText::TELNYX_RULES.each do |rule|
          api(:post, "messaging_profiles/#{profile}/autoresp_configs", key, **rule.merge(resp_text: Agent::IncomingText.fill(rule[:resp_text])))
        end
        api(:patch, "messaging_phone_numbers/#{escape(phone)}", key, messaging_profile_id: profile)
      rescue Carrier::Error => error
        raise Carrier::Error.new("#{error.message} Profile #{profile} was made for #{phone}; delete it in Telnyx before trying again.",
          reason: error.reason, status: error.status, http_code: error.http_code), cause: nil
      end
      profile
    end

    # Attaches `number` to the install's 10DLC campaign (TELNYX__CAMPAIGN_ID),
    # run separately from give_profile once carriers approve the campaign (telnyx:register).
    def self.register_on_campaign(number)
      campaign = setting(:campaign_id) or raise Carrier::Error.new(NO_CAMPAIGN, reason: :credentials_missing), cause: nil
      key = setting(:api_key) or raise Carrier::Error.new(NO_KEY, reason: :credentials_missing), cause: nil
      keep_on_campaign(e164(number), campaign, key)
    end

    # Put back on `campaign` when the number is on none (POST) or another (PUT). The
    # campaign is matched by Telnyx's id or the registry's (campaignId names either).
    def self.keep_on_campaign(phone, campaign, key)
      found = record(api(:get, "10dlc/phone_number_campaigns/#{escape(phone)}", key, missing: true))
      return if found && found.values_at("campaignId", "telnyxCampaignId").include?(campaign)

      body = { phoneNumber: phone, campaignId: campaign }
      found ? api(:put, "10dlc/phone_number_campaigns/#{escape(phone)}", key, **body) : api(:post, "10dlc/phone_number_campaigns", key, **body)
    end

    # One request to Telnyx's API, its answer read as JSON. Not found is nil where `missing`;
    # any other refusal, or no answer, is a Carrier::Error.
    def self.api(verb, path, key, missing: false, **body)
      uri = URI("#{API}/#{path}")
      request = Net::HTTP.const_get(verb.to_s.capitalize).new(uri, "Authorization" => "Bearer #{key}", "Content-Type" => "application/json")
      request.body = body.to_json unless verb == :get
      response = Net::HTTP.start(uri.host, uri.port, nil, use_ssl: true, open_timeout: TIMEOUT, read_timeout: SEND_TIMEOUT, max_retries: 0) { it.request(request) }
      code = response.code.to_i
      return if code == 404 && missing
      raise Carrier::Error.new("Telnyx returned HTTP #{code}.", reason: :server_error, http_code: code), cause: nil if code >= 500

      json = parse(response.body)
      raise Carrier::Error.new("Telnyx returned an unreadable response.", reason: :unreadable_response, http_code: code), cause: nil unless json.is_a?(Hash)
      raise refusal(code, json, key), cause: nil unless response.is_a?(Net::HTTPSuccess)
      json
    rescue *TRANSPORT_ERRORS => problem
      raise Carrier::Error.new("Could not reach Telnyx.", reason: TIMEOUTS[problem.class] || :uncertain_transport, source_class: problem.class), cause: nil
    end

    # The object an answer is about: under "data", or the answer itself (Telnyx's 10DLC pages show both).
    def self.record(json) = json.is_a?(Hash) ? (json["data"].is_a?(Hash) ? json["data"] : json) : nil

    def self.escape(phone) = ERB::Util.url_encode(phone)

    # An answer lost after the request went may mean the text went: Unconfirmed, never tried again.
    def self.send_part(from:, to:, body:, key:)
      post = Net::HTTP::Post.new(MESSAGES, "Authorization" => "Bearer #{key}", "Content-Type" => "application/json")
      post.body = { from: e164(from), to: e164(to), text: body }.to_json
      response = Net::HTTP.start(MESSAGES.host, MESSAGES.port, nil, use_ssl: true, open_timeout: TIMEOUT, read_timeout: SEND_TIMEOUT, max_retries: 0) { it.request(post) }
      code = response.code.to_i
      raise Carrier::Error.new("Telnyx returned HTTP #{code}. The send failed. #{CHECK}", reason: :server_error, http_code: code), cause: nil if code >= 500

      json = parse(response.body)
      unread = Carrier::Error.new("Telnyx returned an unreadable response.", reason: :unreadable_response, http_code: code, outcome_unknown: true)
      raise Carrier::Unconfirmed.new(attempt: unread), cause: nil unless json.is_a?(Hash)
      raise refusal(code, json, key), cause: nil unless response.is_a?(Net::HTTPSuccess)
      at(json, "data", "id").presence || raise(Carrier::Unconfirmed.new(attempt: unread), cause: nil)
    rescue Net::OpenTimeout => problem
      raise Carrier::Error.new("Telnyx timed out opening the connection; the text was not sent.", reason: :connect_timeout, source_class: problem.class), cause: nil
    rescue *TRANSPORT_ERRORS => problem
      reason = TIMEOUTS[problem.class] || :uncertain_transport
      raise Carrier::Unconfirmed.new(attempt: Carrier::Error.new("Could not reach Telnyx.", reason:, source_class: problem.class, outcome_unknown: true)), cause: nil
    end

    # Telnyx's error code is named when it is shaped like one and is not the key.
    def self.refusal(code, json, key)
      status = Array(json["errors"]).first.then { it.is_a?(Hash) ? it["code"].to_s : "" }
      status = Carrier::Error::UNKNOWN_STATUS unless status.match?(/\A[A-Za-z0-9_]{1,40}\z/) && !key.include?(status) && !status.include?(key)
      Carrier::Error.new("Telnyx refused the request (HTTP #{code}; #{status})", reason: :refused, status:, http_code: code)
    end

    # An answer that isn't JSON is nil.
    def self.parse(body)
      JSON.parse(body.to_s)
    rescue JSON::ParserError
      nil
    end

    def self.pause(seconds) = sleep(seconds)

    # What `keys` lead to through objects only: any other shape is nil.
    def self.at(value, *keys) = keys.reduce(value) { |found, key| found[key] if found.is_a?(Hash) }

    def self.setting(key) = DurableAssistants.config(:telnyx, key).presence

    def self.verify_key = Ed25519::VerifyKey.new(Base64.strict_decode64(setting(:public_key).to_s))

    # The app keeps North American numbers as ten digits. Any other number is
    # nil, never cut to its last ten digits, which could be someone else's.
    def self.local(number) = number.to_s.delete(" ()-.")[/\A\+?1(\d{10})\z/, 1]

    # The app's ten digits from ten digits or a +1 number; any other is nil, never cut.
    def self.ten(number) = number.to_s.delete(" ()-.")[/\A(?:\+?1)?(\d{10})\z/, 1]

    # Telnyx wants E.164. The app's ten digits, or a +1 number, are sent; any
    # other number raises before a request, never cut to ten digits.
    def self.e164(number)
      digits = ten(number)
      digits ? "+1#{digits}" : raise(Carrier::Error.new("Telnyx texts only North American numbers. No request was sent."), cause: nil)
    end

    private_class_method :send_part_tried, :send_part, :refusal, :parse, :pause, :at, :setting, :verify_key, :local, :ten, :e164,
      :keep_on_campaign, :api, :record, :escape
  end
end
