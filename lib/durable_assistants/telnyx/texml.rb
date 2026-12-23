require "ed25519"
require "erb"
require "net/http"
require "tempfile"
require "uri"

module DurableAssistants
  module Telnyx
    # Inbound voicemail over Telnyx TeXML and the Telnyx v2 Recordings API:
    # verifies Ed25519 signatures over raw form-encoded webhook bodies, renders
    # TeXML responses, and fetches, downloads (with strict HTTPS/host/size guards),
    # lists, and deletes recordings without ever logging signed download URLs.
    module Texml
      class Error < StandardError; end

      API = "https://api.telnyx.com/v2".freeze
      ID = /\A[A-Za-z0-9_-]{1,128}\z/
      TOLERANCE = 5.minutes
      MAX_RECORDING_SECONDS = 180
      MAX_AUDIO_BYTES = 10.megabytes
      MAX_SWEEP_PAGES = 20
      MAX_REDIRECTS = 2
      TIMEOUT = 15
      DOWNLOAD_TIMEOUT = 30
      # Single place for the voicemail greeting until final copy is approved.
      DEFAULT_GREETING = "Please leave a message after the tone.".freeze
      ALLOWED_DOWNLOAD_HOST = /\A(?:[a-z0-9-]+\.)*(?:s3(?:[.-][a-z0-9-]+)?\.amazonaws\.com|telnyx\.com)\z/i
      TRANSPORT_ERRORS = [
        Timeout::Error, SocketError, SystemCallError, IOError, OpenSSL::SSL::SSLError,
        Net::ProtocolError, Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Zlib::Error
      ].freeze
      private_constant :TRANSPORT_ERRORS, :MAX_REDIRECTS, :TIMEOUT, :DOWNLOAD_TIMEOUT

      def self.configured? = api_key.present?

      def self.connection_id = DurableAssistants.config(:telnyx, :texml_connection_id).to_s.strip.presence

      # Renders the greeting for `agent` from a single template; supports %{assistant}
      # and %{owner} placeholders when customized.
      def self.greeting_for(agent, template: DEFAULT_GREETING)
        assistant = agent&.name.to_s.squish
        owner = agent&.user&.name.to_s.split.first.to_s
        format(template, assistant:, owner:)
      end

      # Verifies Telnyx's Ed25519 signature over "<timestamp>|<raw_body>" within TOLERANCE.
      def self.verified_signature?(raw_body, signature:, timestamp:)
        return false unless signature.present? && timestamp.to_s.match?(/\A\d+\z/)
        return false unless (Time.current.to_i - timestamp.to_i).abs <= TOLERANCE

        key = public_key or return false
        Ed25519::VerifyKey.new(Base64.strict_decode64(key))
          .verify(Base64.strict_decode64(signature), "#{timestamp}|#{raw_body}")
        true
      rescue Ed25519::VerifyError, ArgumentError
        false
      end

      # Returns decoded form fields only when the raw body carries a valid Ed25519 signature.
      def self.verified_form(raw_body, signature:, timestamp:)
        return unless verified_signature?(raw_body, signature:, timestamp:)

        URI.decode_www_form(raw_body.to_s).to_h
      rescue ArgumentError
        nil
      end

      def self.record_xml(greeting:, action_url:, status_callback_url:, max_length: MAX_RECORDING_SECONDS)
        <<~XML
          <?xml version="1.0" encoding="UTF-8"?>
          <Response>
            <Say>#{escape_xml(greeting)}</Say>
            <Record action="#{escape_xml(action_url)}" recordingStatusCallback="#{escape_xml(status_callback_url)}" recordingStatusCallbackEvent="completed absent" maxLength="#{Integer(max_length)}" channels="single" playBeep="true"/>
            <Hangup/>
          </Response>
        XML
      end

      def self.hangup_xml
        <<~XML
          <?xml version="1.0" encoding="UTF-8"?>
          <Response>
            <Hangup/>
          </Response>
        XML
      end

      # North American 10-digit number from ten digits or +1/1 prefix; nil for anything else.
      def self.local_number(number) = number.to_s.delete(" ()-.")[/\A(?:\+?1)?(\d{10})\z/, 1]

      # Fetches one recording's metadata (including fresh download_urls) by RecordingSid.
      # Returns nil on 404.
      def self.fetch_recording(recording_sid)
        sid = valid_id!(recording_sid)
        json = api(:get, "recordings/#{sid}", missing: true)
        json.is_a?(Hash) ? json["data"] : nil
      end

      # Lists recordings from Telnyx paginated through meta.total_pages (bounded by max_pages).
      def self.list_recordings(connection_id: self.connection_id, page_size: 50, max_pages: MAX_SWEEP_PAGES)
        items = []
        page = 1
        loop do
          query = { "page[size]" => page_size.to_s, "page[number]" => page.to_s }
          query["filter[connection_id]"] = connection_id if connection_id.present?
          json = api(:get, "recordings", query:)
          batch = Array(json["data"]).select { it.is_a?(Hash) }
          items.concat(batch)
          total_pages = json.dig("meta", "total_pages").to_i
          break if batch.empty? || total_pages <= page || page >= max_pages
          page += 1
        end
        items
      end

      # Deletes a recording at Telnyx. Returns true on 200, 204, or 404 (already gone).
      def self.delete_recording(recording_sid)
        sid = valid_id!(recording_sid)
        api(:delete, "recordings/#{sid}", missing: true, allow_empty: true)
        true
      end

      # Streams a recording MP3 from an allowlisted HTTPS S3/Telnyx URL into a temporary
      # file, enforcing max_bytes and non-empty body. Never includes the URL in errors.
      def self.download_audio(url, max_bytes: MAX_AUDIO_BYTES)
        uri = safe_download_uri!(url)
        file = Tempfile.new([ "telnyx-voicemail", ".mp3" ], binmode: true)
        stream_audio(uri, file, max_bytes:, redirects: MAX_REDIRECTS)
        raise Error, "Telnyx recording download returned an empty body." if file.size.zero?
        file.rewind
        yield file
      ensure
        file&.close!
      end

      def self.stream_audio(uri, file, max_bytes:, redirects:)
        get = Net::HTTP::Get.new(uri)
        Net::HTTP.start(uri.host, uri.port, nil, use_ssl: true, open_timeout: TIMEOUT, read_timeout: DOWNLOAD_TIMEOUT, max_retries: 0) do |http|
          http.request(get) do |response|
            if response.is_a?(Net::HTTPRedirection) && redirects.positive?
              next_uri = safe_download_uri!(response["location"])
              return stream_audio(next_uri, file, max_bytes:, redirects: redirects - 1)
            end
            raise Error, "Telnyx recording download failed (HTTP #{response.code})." unless response.is_a?(Net::HTTPSuccess)

            written = 0
            response.read_body do |chunk|
              written += chunk.bytesize
              raise Error, "Telnyx recording exceeded maximum allowed size." if written > max_bytes
              file.write(chunk)
            end
          end
        end
      rescue *TRANSPORT_ERRORS
        raise Error, "Could not reach recording host to download voicemail."
      end

      def self.safe_download_uri!(url)
        uri = URI.parse(url.to_s)
        allowed = uri.is_a?(URI::HTTPS) && uri.port == 443 && uri.userinfo.nil? && uri.host.to_s.match?(ALLOWED_DOWNLOAD_HOST)
        raise Error, "Refused disallowed recording download URL." unless allowed
        uri
      rescue URI::InvalidURIError
        raise Error, "Refused disallowed recording download URL."
      end

      def self.api(verb, path, query: nil, missing: false, allow_empty: false)
        key = api_key or raise Error, "No Telnyx API key is configured."
        uri = URI("#{API}/#{path}")
        uri.query = URI.encode_www_form(query) if query.present?
        request = Net::HTTP.const_get(verb.to_s.capitalize).new(uri, "Authorization" => "Bearer #{key}")
        response = Net::HTTP.start(uri.host, uri.port, nil, use_ssl: true, open_timeout: TIMEOUT, read_timeout: TIMEOUT, max_retries: 0) { it.request(request) }
        code = response.code.to_i
        return nil if code == 404 && missing
        raise Error, "Telnyx recordings API returned HTTP #{code}." unless response.is_a?(Net::HTTPSuccess)
        return {} if allow_empty && response.body.to_s.strip.empty?

        json = JSON.parse(response.body.to_s)
        raise Error, "Telnyx recordings API returned an unreadable response." unless json.is_a?(Hash)
        json
      rescue JSON::ParserError
        raise Error, "Telnyx recordings API returned an unreadable response."
      rescue *TRANSPORT_ERRORS
        raise Error, "Could not reach Telnyx recordings API."
      end

      def self.valid_id!(value)
        id = value.to_s
        raise Error, "Invalid Telnyx recording id." unless id.match?(ID)
        id
      end

      def self.escape_xml(text) = ERB::Util.html_escape(text.to_s)
      def self.api_key = DurableAssistants.config(:telnyx, :api_key).presence
      def self.public_key = DurableAssistants.config(:telnyx, :public_key).presence

      private_class_method :stream_audio, :safe_download_uri!, :api, :valid_id!, :escape_xml, :api_key, :public_key
    end
  end
end
