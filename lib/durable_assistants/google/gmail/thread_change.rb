module DurableAssistants::Google
  # One change made to each of up to MAX_IDS Gmail threads the agent found with
  # search_threads: validated before Gmail is asked, made thread by thread, and
  # answered with an outcome for each, so a thread Gmail refused never hides the
  # rest. A sign-in whose scope can't change mail stops at the first refusal and
  # the rest are not attempted. Each kind of change is a subclass, naming its tool
  # (NAME), its outcome's key (DONE), what it does (VERB) and the one Gmail call it makes (#change).
  class Gmail::ThreadChange
    MAX_IDS = 100
    ID_LENGTH = 200
    IDS_SCHEMA = {
      "type" => "array", "minItems" => 1, "maxItems" => MAX_IDS,
      "items" => { "type" => "string", "minLength" => 1, "maxLength" => ID_LENGTH, "pattern" => "^[A-Za-z0-9_-]+$" },
      "description" => "Thread IDs from search_threads. Each distinct ID is changed once."
    }.freeze
    # Either changes mail; https://mail.google.com/ also deletes it for good, which no tool here does.
    SCOPES = %w[ https://www.googleapis.com/auth/gmail.modify https://mail.google.com/ ].freeze
    RECONNECT = "Reconnect Gmail to change mail: call link_to_connect with service gmail, which sends your owner the link. " \
      "Nothing was changed."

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
          next { thread_id: id, done => false, error: "Not attempted. #{blocked}" }
        end
        change(token, id)
        { thread_id: id, done => true }
      rescue InsufficientScope
        blocked = RECONNECT
        { thread_id: id, done => false, error: blocked }
      rescue Unauthorized
        blocked = "Gmail turned away the sign-in. Sign in again on its Connectors page."
        { thread_id: id, done => false, error: blocked }
      rescue Unanswered => problem
        { thread_id: id, done => nil, error: "#{unconfirmed} #{problem.message}" }
      rescue Error => problem
        { thread_id: id, done => false, error: problem.message }
      end
      { results: results }
    end

    private
      def done = self.class::DONE
      def unconfirmed = "#{self.class::VERB} not confirmed."
      def modify(token, id, **labels) = DurableAssistants::Google.request(token, :post, "#{GMAIL}/threads/#{id}/modify", body: labels)
  end
end
