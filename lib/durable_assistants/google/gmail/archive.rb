module DurableAssistants::Google
  class Gmail::Archive
    NAME = "archive_threads"
    MAX_IDS = 100
    ID_LENGTH = 200
    IDS_SCHEMA = {
      "type" => "array", "minItems" => 1, "maxItems" => MAX_IDS,
      "items" => { "type" => "string", "minLength" => 1, "maxLength" => ID_LENGTH, "pattern" => "^[A-Za-z0-9_-]+$" },
      "description" => "Thread IDs from search_threads. Each distinct ID is archived once."
    }.freeze
    SCOPES = %w[ https://www.googleapis.com/auth/gmail.modify https://mail.google.com/ ].freeze
    RECONNECT = "Reconnect this Gmail account on its Connectors page and grant the requested access to archive threads."

    def self.granted?(tokens) = SCOPES.intersect?(tokens.to_h["scope"].to_s.split)

    def initialize(ids)
      unless ids.is_a?(Array) && ids.length.between?(1, MAX_IDS)
        raise Error, "Give between 1 and #{MAX_IDS} Gmail thread IDs."
      end
      unless ids.all? { it.is_a?(String) && it.bytesize.between?(1, ID_LENGTH) && it.ascii_only? && it.match?(/\A[A-Za-z0-9_-]+\z/) }
        raise Error, "Give valid Gmail thread IDs from search_threads."
      end
      @ids = ids.uniq
    end

    def call(token)
      blocked = nil
      results = @ids.map do |id|
        if blocked
          next { thread_id: id, archived: false, error: "Not attempted. #{blocked}" }
        end
        archive(token, id)
      rescue InsufficientScope
        blocked = RECONNECT
        { thread_id: id, archived: false, error: blocked }
      rescue Unauthorized
        blocked = "Gmail turned away the sign-in. Sign in again on its Connectors page."
        { thread_id: id, archived: false, error: blocked }
      rescue Unanswered => problem
        { thread_id: id, archived: nil, error: "Archive not confirmed. #{problem.message}" }
      rescue Error => problem
        { thread_id: id, archived: false, error: problem.message }
      end
      { results: results }
    end

    private
      def archive(token, id)
        DurableAssistants::Google.request(token, :post, "#{GMAIL}/threads/#{id}/modify", body: { removeLabelIds: [ "INBOX" ] })
        { thread_id: id, archived: true }
      end
  end
end
