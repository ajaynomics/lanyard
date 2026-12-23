require "net/http"
require "securerandom"

module DurableAssistants
  module Telnyx
    # Thin, swappable OpenAI audio transcription client for saved voicemail MP3s,
    # using VOICE__API_KEY and VOICE__TRANSCRIPTION_MODEL (config/voice.yml).
    # Returns nil without making a network call when VOICE__API_KEY is absent.
    module Transcriber
      class Error < StandardError; end

      URL = URI("https://api.openai.com/v1/audio/transcriptions")
      DEFAULT_MODEL = "gpt-transcribe".freeze
      OPEN_TIMEOUT = 10
      READ_TIMEOUT = 60
      TRANSPORT_ERRORS = [
        Timeout::Error, SocketError, SystemCallError, IOError, OpenSSL::SSL::SSLError,
        Net::ProtocolError, Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Zlib::Error
      ].freeze
      private_constant :TRANSPORT_ERRORS, :OPEN_TIMEOUT, :READ_TIMEOUT

      def self.configured? = api_key.present?

      def self.model = DurableAssistants.config(:voice, :transcription_model, default: DEFAULT_MODEL).to_s.strip.presence || DEFAULT_MODEL

      def self.transcribe(io, filename: "voicemail.mp3", model: self.model)
        key = api_key or return nil
        boundary = "----VoicemailBoundary#{SecureRandom.hex(12)}"
        post = Net::HTTP::Post.new(URL,
          "Authorization" => "Bearer #{key}",
          "Content-Type" => "multipart/form-data; boundary=#{boundary}")
        post.body = multipart_body(boundary, model:, filename:, bytes: io.read.to_s.b)

        response = Net::HTTP.start(URL.host, URL.port, nil, use_ssl: true,
          open_timeout: OPEN_TIMEOUT, read_timeout: READ_TIMEOUT, max_retries: 0) { it.request(post) }
        raise Error, "Audio transcription failed (HTTP #{response.code})." unless response.is_a?(Net::HTTPSuccess)

        json = JSON.parse(response.body.to_s)
        text = json["text"] if json.is_a?(Hash)
        raise Error, "Audio transcription returned an unreadable response." unless text.is_a?(String)
        text.strip
      rescue JSON::ParserError
        raise Error, "Audio transcription returned an unreadable response."
      rescue *TRANSPORT_ERRORS
        raise Error, "Could not reach audio transcription service."
      end

      def self.multipart_body(boundary, model:, filename:, bytes:)
        safe_name = filename.to_s.gsub(/[^A-Za-z0-9._-]/, "_")
        body = +"".b
        body << "--#{boundary}\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\n#{model}\r\n".b
        body << "--#{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"#{safe_name}\"\r\nContent-Type: audio/mpeg\r\n\r\n".b
        body << bytes
        body << "\r\n--#{boundary}--\r\n".b
      end

      def self.api_key = DurableAssistants.config(:voice, :api_key).presence

      private_class_method :multipart_body, :api_key
    end
  end
end
