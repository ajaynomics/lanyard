require "net/http"
require "uri"
require "zlib"

module DurableAssistants
  # The API password is the whole account's (docs/phone.md). This is the only
  # code that holds it, from the install or from its workspace's vault entry
  # for each request. It only asks the provider for the operations declared here.
  module Voipms
    URL = URI("https://voip.ms/api/v1/rest.php")
    METHODS = %w[ sendSMS sendMMS getSMS getMMS getDIDsInfo setSMS getVoicemails setVoicemail getRecordings setRecording getRecordingFile
                  getRateCentersCAN getDIDsCAN searchDIDsCAN orderDID ].freeze
    # One SMS: voip.ms's sendSMS takes up to 160 characters. That is 160 in
    # GSM-7, the default SMS alphabet, where each of GSM7_ESCAPED takes two; a
    # text with any character outside GSM-7 goes as UCS-2, 70 to an SMS.
    # A text that fits one SMS goes as one (sms?). SMS_LIMIT is what one SMS
    # holds whatever its characters, and what each part of a longer text holds
    # (parts): standalone SMS, unnumbered, never MMS. In December 2026 a 187-character MMS never arrived, a 200-character
    # answer sent as four numbered 70-character SMS reached the phone as two,
    # and numbered 160-character parts were dropped (docs/phone.md).
    GSM7_LIMIT = 160
    SMS_LIMIT = 70
    GSM7 = "@\u00a3$\u00a5\u00e8\u00e9\u00f9\u00ec\u00f2\u00c7\n\u00d8\u00f8\r\u00c5\u00e5\u0394_\u03a6\u0393\u039b\u03a9\u03a0\u03a8\u03a3\u0398\u039e\u00c6\u00e6\u00df\u00c9 !\"#\u00a4%&'()*+,-./0123456789:;<=>?" \
      "\u00a1ABCDEFGHIJKLMNOPQRSTUVWXYZ\u00c4\u00d6\u00d1\u00dc\u00a7\u00bfabcdefghijklmnopqrstuvwxyz\u00e4\u00f6\u00f1\u00fc\u00e0".freeze
    GSM7_ESCAPED = "\f^{}\\[~]|\u20ac".freeze
    TEXT_LIMIT = 2048 # the longest text, in parts
    # Typographic characters outside GSM-7, as the GSM-7 a phone shows for them. One curly apostrophe made a text
    # UCS-2, 70 to an SMS, and a 90-character answer went as two texts; folded, it goes whole as one (#plain).
    PLAIN = { "\u2019" => "'", "\u2018" => "'", "\u201c" => '"', "\u201d" => '"', "\u2013" => "-", "\u2014" => "-",
              "\u2026" => "...", "\u00a0" => " " }.freeze
    # Seconds between the parts of one text. Inferred, not proven: voip.ms
    # gives no delivery receipts, but two parts sent a second apart reached a
    # phone with the first late or lost, while two sent five seconds apart
    # arrived in order. Nothing that must be read whole, a code or an ask for
    # a yes, goes in parts (ApprovalPhone#code_text, ApprovalText#ask).
    PART_GAP = 5
    # Between sentences, never at a line's end: a reply of ten short lines split at each went as ten texts.
    SENTENCE_END = /(?<=[.!?])\s+/
    # In her own reply: between sentences on one line, never after a list's number ("1. Monday").
    LINE_SENTENCE_END = /(?<=[.!?])(?<!^\d\.)(?<!^\d\d\.)[ \t]+/
    TIMEOUT = 15 # seconds to connect, and to answer a lookup
    # voip.ms has answered a send after 17 to 19 seconds, having sent it.
    SEND_TIMEOUT = 45
    # Its clock and ours may differ; a match must still be the same words, from and to the same numbers.
    CLOCK_SLACK = 2.minutes
    TRANSPORT_ERRORS = [ Timeout::Error, SocketError, SystemCallError, IOError, OpenSSL::SSL::SSLError,
                         Net::ProtocolError, Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Zlib::Error ].freeze
    private_constant :TRANSPORT_ERRORS

    # A syntactically valid status can still echo a credential. Codes from the
    # ecliptical/voip-ms client’s status catalog (retrieved 2026-11-22) are always
    # named; others only when they share nothing with the credentials (Error.response):
    # https://github.com/ecliptical/voip-ms/blob/e3e65e13046bf2778b8a240195e2102fc40eb92e/tools/api-statuses.json
    KNOWN_REFUSAL_STATUSES = %w[
      Invalid_threshold Unable_to_purchase account_with_dids api_limit_exceeded api_not_enabled
      can_have_only_one_profile_without_pin cancel_failed conference_member_relation_not_found did_in_use
      did_limit_reached duplicated_name duplicated_pin e911_disabled e911_pending error_deleting_msg
      error_moving_msg exceeds_file_size existing_did forwards_exceeded handoff_rate_limited invalid_account
      invalid_address invalid_admin invalid_agent_ring_timeout invalid_ai_agent invalid_allowedcodecs
      invalid_announce_join_leave invalid_announce_only_user invalid_announce_position_frequency
      invalid_announce_round_seconds invalid_announce_user_count invalid_area_code invalid_attach_file
      invalid_attachid invalid_attachmessage invalid_authtype invalid_authtype_h323 invalid_authtype_iax2
      invalid_balancemanagement invalid_base_recording invalid_billingtype invalid_call_type
      invalid_callback invalid_callback_enable invalid_callback_retry invalid_callerid
      invalid_callerid_override invalid_calleridprefix invalid_callhunting invalid_callparking
      invalid_callrecording invalid_canada_routing invalid_carrier invalid_charge invalid_city
      invalid_client invalid_cnam invalid_codec invalid_conference invalid_contact invalid_country
      invalid_countryid invalid_credentials invalid_date invalid_date_from invalid_daterange
      invalid_datetime invalid_dayrange invalid_delay_before invalid_deletemessage invalid_description
      invalid_destination invalid_destination_folder invalid_devicetype invalid_dialtime invalid_did
      invalid_digit_timeout invalid_digits invalid_disa invalid_diversion_header invalid_drop_silence
      invalid_dst invalid_dtmf_digits invalid_dtmfmode invalid_email invalid_email_attachment_format
      invalid_email_enable invalid_enable_ip_restriction invalid_enable_pop_restriction invalid_endhour
      invalid_endminute invalid_extension invalid_extension_length invalid_extension_prefix
      invalid_extensions invalid_failover_header invalid_fax_id invalid_file invalid_filter
      invalid_firstname invalid_foc_enddate invalid_foc_startdate invalid_folder invalid_folder_id
      invalid_forward_enable invalid_forwarding invalid_forwarding_did invalid_frequency_announcement
      invalid_from_number invalid_fullname invalid_id invalid_if_announce_position_enabled_report_e
      invalid_internaldialtime invalid_internalvoicemail invalid_internationalroute invalid_invoice_type
      invalid_ip invalid_ip_auth invalid_ip_iax2 invalid_ivr invalid_jitter_buffer invalid_join_announcement
      invalid_join_empty_type invalid_language invalid_lastname invalid_listened invalid_location
      invalid_lockinternational invalid_mailbox invalid_max_expiry invalid_maximum_callers
      invalid_maximum_wait_time invalid_member invalid_member_delay invalid_message_num invalid_method
      invalid_minute invalid_mixed_numbers invalid_monthly invalid_musiconhold invalid_name invalid_nat
      invalid_note invalid_number invalid_number_canadian invalid_number_exist invalid_number_fax
      invalid_number_porttype invalid_number_us invalid_numbermembers invalid_order invalid_package
      invalid_password invalid_password_auth invalid_password_ilegal_characters
      invalid_password_lessthan_8characters_long invalid_password_missing_lowercase
      invalid_password_missing_number invalid_password_missing_uppercase invalid_pause invalid_payment
      invalid_phonebook invalid_phonenumber invalid_pin invalid_pin_number invalid_playinstructions
      invalid_pop_restriction invalid_port_status invalid_portingid invalid_porttype invalid_priority
      invalid_priority_weight invalid_protocol invalid_provider_account invalid_provider_name
      invalid_province invalid_quantity invalid_query invalid_queue invalid_quiet invalid_record_calls
      invalid_recording invalid_recording_sound_error_menu invalid_recording_sound_get_pin
      invalid_recording_sound_has_joined invalid_recording_sound_has_left
      invalid_recording_sound_invalid_pin invalid_recording_sound_join invalid_recording_sound_kicked
      invalid_recording_sound_leave invalid_recording_sound_locked invalid_recording_sound_locked_now
      invalid_recording_sound_muted invalid_recording_sound_only_one invalid_recording_sound_only_person
      invalid_recording_sound_other_in_party invalid_recording_sound_participants_muted
      invalid_recording_sound_participants_unmuted invalid_recording_sound_place_into_conference
      invalid_recording_sound_there_are invalid_recording_sound_unlocked_now invalid_recording_sound_unmuted
      invalid_report_hold_time_agent invalid_resellerclient invalid_resellernextbilling
      invalid_resellerpackage invalid_response_timeout invalid_retry_timer invalid_ring_inuse
      invalid_ringgroup invalid_route invalid_routing_header invalid_rtp_hold_timeout invalid_rtp_timeout
      invalid_saycallerid invalid_saytime invalid_security_code invalid_serverpop invalid_setup
      invalid_silence_threshold invalid_sip_traffic invalid_sipuri invalid_skippassword
      invalid_smpp_password invalid_smpp_url invalid_smpp_username invalid_sms invalid_sms_forward
      invalid_snn invalid_speed_dial invalid_start_muted invalid_starthour invalid_startminute invalid_state
      invalid_statement_name invalid_strategy invalid_street_name invalid_street_number
      invalid_talk_detection invalid_talking_threshold invalid_tfnumber_porttype
      invalid_thankyou_for_your_patience invalid_timecondition invalid_timeout invalid_timerange
      invalid_timezone invalid_to_number invalid_transcription_email invalid_transcription_format
      invalid_transcription_locale invalid_transcription_redaction invalid_transcription_sentiment
      invalid_transcription_summary invalid_type invalid_urgent invalid_username invalid_voice_announcement
      invalid_voicemailsetup invalid_weekdayend invalid_weekdaystart invalid_wrapup_time invalid_zip
      ip_not_enabled limit_reached location_already_exists location_linked_to_subaccount location_not_found
      max_phonebook member_already_included members_exceeded message_empty message_not_found
      method_maintenance mismatch_email_confirm mismatch_password_confirm missing_account missing_address
      missing_agent_ring_timeout missing_ai_agent missing_allowedcodecs missing_attachmessage
      missing_authtype missing_balancemanagement missing_billingtype missing_callback missing_callerid
      missing_callhunting missing_callparking missing_callrecording missing_carrier missing_charge
      missing_choices missing_city missing_client missing_cnam missing_codec missing_conference
      missing_country missing_countryid missing_credentials missing_datetime missing_delay_before
      missing_deletemessage missing_description missing_devicetype missing_dialtime missing_did
      missing_digit_timeout missing_digits missing_disa missing_dtmfmode missing_email missing_email_confirm
      missing_enable missing_endhour missing_endminute missing_failover_busy missing_failover_noanswer
      missing_failover_unreachable missing_file missing_filter missing_firstname missing_folder
      missing_forwarding missing_from_date missing_fullname missing_id
      missing_if_announce_position_enabled_report_e missing_internationalroute missing_ip missing_ip_h323
      missing_ip_restriction missing_ivr missing_join_when_empty missing_language missing_lastname
      missing_leave_when_empty missing_length missing_listened missing_location missing_location_name
      missing_lockinternational missing_mailbox missing_member missing_members missing_message_num
      missing_method missing_minute missing_monthly missing_musiconhold missing_name missing_nat
      missing_number missing_numbers missing_package missing_params missing_password
      missing_password_confirm missing_payment missing_phonebook missing_phonenumber missing_pin
      missing_playinstructions missing_pop_restriction missing_priority missing_priority_weight
      missing_protocol missing_province missing_query missing_recording missing_report_hold_time_agent
      missing_resellerclient missing_resellerpackage missing_response_timeout missing_ring_inuse
      missing_ring_strategy missing_ringgroup missing_route missing_routing missing_saycallerid
      missing_saytime missing_serverpop missing_setup missing_sipuri missing_skippassword missing_sms
      missing_speed_dial missing_start missing_starthour missing_startminute missing_state
      missing_street_name missing_street_number missing_thankyou_for_your_patience missing_timecondition
      missing_timeout missing_timezone missing_to_date missing_transcription_email
      missing_transcription_locale missing_type missing_urgent missing_uri missing_username
      missing_voicemailsetup missing_weekdayend missing_weekdaystart missing_zip moving_fail name_toolong
      no_account no_attachments no_base64file no_callback no_callhunting no_callparking no_callstatus no_cdr
      no_change_billingtype no_client no_conference no_did no_disa no_filter no_forwarding no_ivr no_mailbox
      no_member no_message no_messages no_numbers no_package no_phonebook no_provision no_provision_update
      no_queue no_rate no_recording no_ringgroup no_sequences no_sipuri no_sms no_timecondition
      non_sufficient_funds note_toolong order_failed problem_sending_mail provider_outofservice
      recording_in_use_caller_id_filtering recording_in_use_caller_timecondition recording_in_use_did
      recording_in_use_ivr recording_in_use_queue repeated_ip reserved_ip
      rtp_timeout_greater_than_rtp_hold_timeout same_did_billingtype sent_fail sipuri_in_phonebook
      sms_apply_regulations sms_failed sms_toolong sms_wait_message tls_error unavailable_info
      unsifficient_stock used_description used_email used_extension used_extension_in_location used_filter
      used_ip used_name used_number used_password used_speed_dial used_username weak_password
    ].each(&:freeze).freeze
    private_constant :KNOWN_REFUSAL_STATUSES

    # A send that may have gone stays separate from an Error. Its caller may
    # look for the text but must never submit it again.
    class Unconfirmed < StandardError
      def initialize(attempt:, readback: nil)
        super("Delivery is unknown. Send: #{attempt.diagnostic}. Readback: #{readback&.diagnostic || 'no matching text was listed'}.")
      end
    end

    # A workspace's own account (Workspace#voipms_account): the vault entry
    # holding its API username and password, read as `reader`, one of its
    # agents. Holds the entry's name, never what is in it.
    Account = Data.define(:vault_entry, :reader) do
      def inspect = "#<Voipms::Account>"
      alias_method :to_s, :inspect
    end

    def self.setting(key) = DurableAssistants.config(:voipms, key).presence

    # A workspace's own account needs none of the install's.
    def self.configured?(account = nil) = account.present? || (setting(:username).present? && setting(:password).present?)

    def self.number_settings(account:)
      NumberSettings.new(->(method, **fields) { request(method, account:, **fields) })
    end

    def self.greetings(account:)
      Greetings.new(->(method, **fields) { request(method, account:, **fields) })
    end

    # Finding and buying a number (PhoneNumberOrder), on the install's account.
    # Canada only: a province is the region, as voip.ms names it. No US number
    # is ever asked for.
    COUNTRIES = { "CA" => [ "CAN", :province ] }.freeze
    NO_NUMBERS = %w[ no_did no_numbers no_ratecenter ].freeze

    def self.rate_centers_in(country:, region:)
      suffix, region_field = COUNTRIES.fetch(country)
      answer = request("getRateCenters#{suffix}", account: nil, nothing: NO_NUMBERS, region_field => region)
      Array(answer["ratecenters"]).select { it.is_a?(Hash) && it["available"] == "yes" }.map { it["ratecenter"].to_s }
    end

    # Each number as voip.ms lists it: "did", and "sms" ("1") where it says.
    def self.numbers_in(country:, region:, rate_center: nil)
      suffix, region_field = COUNTRIES.fetch(country)
      answer = request("getDIDs#{suffix}", account: nil, nothing: NO_NUMBERS, region_field => region, **{ ratecenter: rate_center }.compact)
      Array(answer["dids"]).select { it.is_a?(Hash) }
    end

    def self.search_numbers(country:, starting:)
      suffix, _ = COUNTRIES.fetch(country)
      answer = request("searchDIDs#{suffix}", account: nil, nothing: NO_NUMBERS, type: "starts", query: starting)
      Array(answer["dids"]).select { it.is_a?(Hash) }
    end

    # Buys the number: voip.ms says an order cannot be undone. Calls ring
    # `routing` (as voip.ms writes it, "account:<sub account>") through the
    # server `pop`, for a minute, billed per minute, without caller-name lookups.
    def self.order_number(number, routing:, pop:)
      request("orderDID", account: nil, did: number, routing: routing, pop: pop, dialtime: 60, cnam: 0, billing_type: 1)
    end

    # With a callback, voip.ms asks it for each text the number gets, by GET,
    # and again until it answers "ok" (TextWebhooksController).
    def self.enable_sms(number, callback: nil)
      asks = { url_callback_enable: 1, url_callback: callback, url_callback_retry: 1 } if callback
      request("setSMS", account: nil, did: number, enable: 1, **asks.to_h)
    end

    # The install's account's numbers, as ten digits (getDIDsInfo).
    def self.account_numbers
      Array(request("getDIDsInfo", account: nil, nothing: %w[ no_did ])["dids"]).select { it.is_a?(Hash) }.map { it["did"].to_s }
    end

    TOO_LONG = "Nothing was sent: part of this text, a link most likely, is longer than one text can hold. " \
      "Send the link by email, or ask for a shorter one.".freeze

    # One text from `from` to `to`, both ten digits, through `account`, or the
    # install's without one: one SMS, or standalone SMS parts past it (parts).
    # `body` may be several texts, which go as one run of parts. The first
    # part goes now; each later one is yielded, in order, with whether it is
    # the last, for its sender to send one at a time (Agent#text): nothing
    # waits here.
    # voip.ms's id for the first part. A part voip.ms refuses (a JSON status:
    # nothing went) is sent again, alone, up to `tries` in all; one it took,
    # or may have, never is.
    # Every part of a text, in order, PART_GAP seconds apart, here and now: one
    # caller sends them all, so nothing else it sends lands between them. The
    # last part's id. A part after the first that fails or may not have gone
    # stops the rest and leaves the text unconfirmed, never refused: the first went.
    def self.send_text(from:, to:, body:, account: nil, tries: 1, reply: false)
      first, *later = all = Array(body).flat_map { parts(it, reply:) }
      # voip.ms refuses a part past one SMS, and one refused after the first leaves the text half gone: checked first.
      raise Error.new(TOO_LONG, reason: :too_long), cause: nil unless all.all? { sms?(it) }
      id = send_part_tried(from:, to:, body: first, account:, tries:)
      sent(1, all.size, id)
      later.each.with_index(2) do |part, number|
        pause(PART_GAP)
        id = send_part_tried(from:, to:, body: part, account:, tries:)
        sent(number, all.size, id)
      rescue Error => error
        raise Unconfirmed.new(attempt: error), cause: nil
      end
      id
    end

    # One part, sent again while voip.ms refuses it, up to `tries` in all.
    def self.send_part_tried(from:, to:, body:, account: nil, tries: 1)
      again_if_refused(tries) { send_part(from:, to:, body:, account:) }
    end

    # Whether `body` fits one SMS: GSM7_LIMIT, or SMS_LIMIT past GSM-7, as it is sent (#plain).
    def self.sms?(body) = units(plain(body)) <= (gsm7?(plain(body)) ? GSM7_LIMIT : SMS_LIMIT)

    # A text as it is sent: its typographic characters in their GSM-7 forms (PLAIN); anything else past GSM-7 stays.
    def self.plain(text) = text.to_s.gsub(Regexp.union(PLAIN.keys), PLAIN)

    # A text that fits one SMS (sms?) goes whole as one; live, part 1 of a
    # two-part approval ask was taken by voip.ms and never reached the phone.
    # Past one SMS, standalone parts of at most SMS_LIMIT, each read alone:
    # split between sentences, then between words, unnumbered. A word longer
    # than a part (a link) goes alone, whole.
    #
    # Her own reply (reply: true) goes in the fewest SMS: each part one SMS
    # (GSM7_LIMIT, or SMS_LIMIT past GSM-7) of whole lines with their breaks,
    # a longer line split between sentences, then words. Live, a numbered
    # answer split between sentences went as seven texts, its numbers lost.
    def self.parts(body, reply: false)
      body = plain(body)
      return [ body ] if sms?(body)
      return reply_parts(body) if reply
      pack(body.strip.split(SENTENCE_END).flat_map { units(it, false) > SMS_LIMIT ? pack(it.split) : [ it ] })
    end

    def self.pack(pieces)
      pieces.reject(&:blank?).each_with_object([]) do |piece, parts|
        if parts.any? && units("#{parts.last} #{piece}", false) <= SMS_LIMIT then parts.last << " " << piece
        else parts << +piece
        end
      end
    end

    def self.reply_parts(body)
      return [ body ] if sms?(body)
      gsm7 = gsm7?(body)
      limit = gsm7 ? GSM7_LIMIT : SMS_LIMIT
      pieces = body.strip.split(/(\n+)/).each_slice(2).flat_map do |line, breaks|
        words = units(line, gsm7) > limit ? line.split(LINE_SENTENCE_END).flat_map { units(it, gsm7) > limit ? it.split : [ it ] } : [ line ]
        words.reject(&:blank?).each_with_index.map { |word, index| [ word, index == words.size - 1 ? breaks.to_s : " " ] }
      end
      pack_lines(pieces, limit, gsm7)
    end

    # Pieces, each with what follows it (a space, or its line's breaks), in as few parts within `limit` as they go.
    def self.pack_lines(pieces, limit, gsm7)
      pieces.each_with_index.each_with_object([]) do |((piece, _), index), parts|
        joined = "#{parts.last}#{pieces[index - 1].last}#{piece}" if parts.any?
        if joined && units(joined, gsm7) <= limit then parts[-1] = joined
        else parts << piece
        end
      end
    end

    def self.gsm7?(text) = text.each_char.all? { GSM7.include?(it) || GSM7_ESCAPED.include?(it) }

    # Its length in one SMS: GSM-7 septets, or UCS-2 units past GSM-7.
    def self.units(text, gsm7 = gsm7?(text))
      gsm7 ? text.length + text.each_char.count { GSM7_ESCAPED.include?(it) } : text.encode(Encoding::UTF_16LE).bytesize / 2
    end

    # One line per part voip.ms took: its number and voip.ms's id, never the words or the numbers.
    def self.sent(number, of, id) = Rails.logger.info("voipms sent part #{number}/#{of} id=#{id}")

    def self.again_if_refused(tries)
      yield
    rescue Error => error
      raise unless error.reason == :refused && (tries -= 1).positive?
      pause(PART_GAP)
      retry
    end

    def self.send_part(from:, to:, body:, account:)
      started = Time.current
      request("sendSMS", account:, read_timeout: SEND_TIMEOUT, did: from, dst: to, message: body)["sms"]
    rescue Error => error
      raise unless error.outcome_unknown?

      found = begin
        listed_id(from: from, to: to, body: body, since: started, account: account)
      rescue Error => readback
        raise Unconfirmed.new(attempt: error, readback:), cause: nil
      end
      found || raise(Unconfirmed.new(attempt: error), cause: nil)
    end

    # The id of the text `from` sent `to` with these words since `since`, as
    # voip.ms lists its last part, asked of the account that sent it; nil when
    # it doesn't. An Error when the list can't be had, which says nothing either way.
    def self.sent_id(from:, to:, body:, since:, account: nil, reply: false)
      listed_id(from:, to:, body: parts(body, reply:).last, since:, account:)
    end

    # One part as voip.ms lists it.
    def self.listed_id(from:, to:, body:, since:, account:)
      answer = request("getSMS", account:, nothing: %w[ no_sms ], did: from, contact: to, type: 0, timezone: 0, limit: 50,
        from: (since - 1.day).utc.to_date.iso8601, to: 1.day.from_now.utc.to_date.iso8601)
      found = Array(answer["sms"]).select do |message|
        message.is_a?(Hash) && message["did"].to_s == from && message["contact"].to_s == to && message["type"].to_s == "0" &&
          message["message"].to_s == body && sent_at(message["date"])&.after?(since - CLOCK_SLACK)
      end
      found.map { it["id"].to_s }.select { it.match?(/\A\d+\z/) }.map(&:to_i).max
    end

    # A text the install's account received, by voip.ms's id for it, as voip.ms
    # itself lists it: { from:, to:, body:, at: }, or nil when it lists none.
    # Asked only when the callback leaves out the text's words (TextReceiveJob.received).
    Received = Data.define(:from, :to, :body, :at)
    def self.received_text(id)
      answer = request("getSMS", account: nil, nothing: %w[ no_sms ], sms: id, type: 1, timezone: 0,
        from: 1.day.ago.utc.to_date.iso8601, to: 1.day.from_now.utc.to_date.iso8601)
      found = Array(answer["sms"]).find { it.is_a?(Hash) && it["id"].to_s == id.to_s && it["type"].to_s == "1" } or return
      at = sent_at(found["date"]) or return
      Received.new(from: found["contact"].to_s, to: found["did"].to_s, body: found["message"].to_s, at: at)
    end

    # Asked for in UTC (timezone 0).
    def self.sent_at(date) = (Time.find_zone!("UTC").strptime(date.to_s, "%Y-%m-%d %H:%M:%S") rescue nil)

    def self.pause(seconds) = sleep(seconds)
    private_class_method :sent_at, :send_part, :listed_id, :pause, :gsm7?, :units, :sent, :again_if_refused, :pack, :reply_parts, :pack_lines

    # A POST, so the password is never in a URL that something might log. As
    # multipart/form-data: voip.ms answers a URL-encoded form with a SOAP
    # "Bad Request" (HTTP 500), and takes the same fields as multipart.
    # `nothing`: the statuses voip.ms answers a list with when it has none.
    def self.request(method, account:, read_timeout: TIMEOUT, nothing: [], **params)
      raise ArgumentError, "Not an allowed voip.ms operation" unless METHODS.include?(method)

      username, password = credentials(account)
      post = Net::HTTP::Post.new(URL)
      multipart(post, api_username: username, api_password: password, method: method, **params)
      text_send = %w[ sendSMS sendMMS ].include?(method)
      # Surface an explicit IP refusal on a send instead of trying another connection.
      retries_left = text_send ? 0 : 2

      loop do
        response = perform_post(post, read_timeout:)
        raise Error.server_failure(response.code), cause: nil if text_send && response.is_a?(Net::HTTPServerError)

        answer = parse_response(response.body)
        # Without a usable response, a text may already have gone.
        unless answer.is_a?(Hash)
          raise Error.response(response.code, status: nil, json: false, outcome_unknown: text_send), cause: nil
        end

        if response.is_a?(Net::HTTPSuccess)
          return answer if answer["status"] == "success"
          return {} if nothing.include?(answer["status"])

          # The provider checks API IP access before dispatching the operation.
          if answer["status"] == "ip_not_enabled" && retries_left.positive?
            retries_left -= 1
            next
          end
        end

        # A text callback holds the install's token (VOIPMS__SMS_TOKEN), so a status echoing it is not named either.
        raise Error.response(response.code, status: answer["status"], json: true, credentials: [ username, password, *params[:url_callback] ]), cause: nil
      end
    end
    private_class_method :request

    def self.perform_post(post, read_timeout:)
      attempted = false
      Net::HTTP.start(URL.host, URL.port, use_ssl: true, open_timeout: TIMEOUT, read_timeout:) do |http|
        attempted = true
        http.request(post)
      end
    rescue *TRANSPORT_ERRORS => problem
      raise Error.transport(problem, attempted: attempted), cause: nil
    end
    private_class_method :perform_post

    def self.parse_response(body)
      JSON.parse(body, allow_duplicate_key: false)
    rescue JSON::ParserError, TypeError
      nil
    end
    private_class_method :parse_response

    # The install's, or read from the vault for this one request and never
    # kept. An entry saved for another site, or for none, is refused, so no
    # other site's password is sent to voip.ms. An Error, before anything is
    # sent, when it can't be read.
    def self.credentials(account)
      if account
        entry = Passbolt.sign_in_by_name(account.reader, account.vault_entry)
        unless entry.host == URL.host || entry.host&.end_with?(".#{URL.host}")
          raise Error.new("The saved sign-in is not for voip.ms. No request was sent.", reason: :credential_origin), cause: nil
        end
        username, password = entry.username, entry.password
      else
        username, password = setting(:username), setting(:password)
      end
      if username.blank? || password.blank?
        raise Error.new("No voip.ms API username and password are configured. No request was sent.", reason: :credentials_missing), cause: nil
      end
      [ username, password ]
    rescue Passbolt::Error => error
      raise Error.new("Could not read the saved voip.ms sign-in. No request was sent.", reason: :credentials_unavailable,
        source_class: error.class), cause: nil
    end
    private_class_method :credentials

    # Built here rather than by Net::HTTP#set_form, which builds it only as it
    # sends, so a test could not read what was sent.
    def self.multipart(post, **fields)
      boundary = SecureRandom.hex(24)
      post.content_type = "multipart/form-data; boundary=#{boundary}"
      post.body = fields.map { |name, value| %(--#{boundary}\r\nContent-Disposition: form-data; name="#{name}"\r\n\r\n#{value}\r\n) }.join.b +
        "--#{boundary}--\r\n"
    end
    private_class_method :multipart
  end
end
