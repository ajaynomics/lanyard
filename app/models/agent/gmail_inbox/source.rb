class Agent::GmailInbox::Source
  # Gmail gave a history page token it gave before (#read): followed, it would give the same pages forever.
  class RepeatedPageToken < StandardError; end

  TRANSIENT = [ DurableAssistants::Google::Error, DurableAssistants::PiDurable::Client::Error ].freeze

  def initialize(inbox, agent:, connector:)
    @inbox, @agent, @connector = inbox, agent, connector
  end

  def fetch
    return unless permitted?
    return @inbox.pause!("Choose a Gmail connector in this workspace.") unless @connector
    return @inbox.pause!("#{@connector.user} left #{@connector.workspace}, so their Gmail connection is off. Turn the inbox back on with a Gmail connection that’s on.") if @connector.held?

    read_outage = PollingOutage.new("gmail_inbox_read/#{@inbox.id}")
    PollingOutage.new("gmail_inbox/#{@inbox.id}").ride_out(TRANSIENT) do
      McpServer::Google.new(@connector).read_gmail_inbox do |gmail|
        next unless permitted?

        profile = gmail.profile
        next unless permitted?
        unless profile.email == @inbox.mailbox
          next @inbox.pause!("The connector is signed in to a different Gmail account. Sign in to the chosen mailbox, then turn copying back on.")
        end

        read(gmail, baseline: profile.history_id)
        read_outage.recover
      end
    end
  rescue McpServer::SignInNeeded
    pause_for_sign_in
  rescue ActiveRecord::StaleObjectError
    # Someone turned off or changed this inbox while the read was in flight.
  rescue Conversation::Mismatch, Conversation::ImagesRefused, Conversation::Submission::Refused, Mail::Field::ParseError, RepeatedPageToken => problem
    read_outage.report(
      problem,
      severity: :error,
      context: { gmail_inbox_id: @inbox.id, agent_id: @agent.id },
      log: "Gmail inbox #{@inbox.id}: not read (#{problem.class.name})"
    )
  end

  private
    def permitted?
      Agent::GmailInbox.uncached do
        return false unless @inbox.current_permission?
        return true if @inbox.enabled_by_owner?

        @inbox.pause!("The workspace owner changed.")
        false
      end
    end

    def pause_for_sign_in
      @inbox.pause!("Sign in to the Gmail connector, then turn its inbox back on.") if @inbox.current_permission?
    rescue ActiveRecord::StaleObjectError
      # A newer choice belongs to the owner, not the poll that failed.
    end

    def read(gmail, baseline:)
      return @inbox.update!(history_id: baseline) unless @inbox.history_id

      page_token, seen = nil, Set.new
      loop do
        return unless permitted?

        page = gmail.history(@inbox.history_id, page_token: page_token)
        page.message_ids.each { |id| deliver(gmail, id) }
        return unless permitted?
        page_token = page.next_page_token
        break @inbox.update!(history_id: page.history_id) unless page_token
        raise RepeatedPageToken, "Gmail inbox #{@inbox.id}: history page token repeated" unless seen.add?(page_token)
      end
    rescue DurableAssistants::Google::GmailInbox::ExpiredHistory => problem
      Rails.logger.warn("Gmail inbox #{@inbox.id}: history expired; starting at the current history ID")
      Rails.error.report(problem, handled: true, severity: :warning, context: { gmail_inbox_id: @inbox.id, agent_id: @agent.id })
      @inbox.update!(history_id: baseline) if permitted?
    end

    def deliver(gmail, id)
      receipts = @inbox.receipts.where(mailbox: @inbox.mailbox)
      return if receipts.exists?(gmail_message_id: id)
      return unless permitted?

      message = gmail.raw_message(id)
      return if message.label_ids.include?("SENT")

      mail = Mail.new(message.body)
      return if Array(mail.from).any? { it.casecmp?(@inbox.mailbox) }
      return unless permitted?

      fallback = Digest::SHA256.hexdigest([ @inbox.mailbox, id ].to_json)
      ReceivedMail.new(mail, message_id: mail.message_id.presence || "#{fallback}@gmail.invalid", source: :gmail).deliver_to(@agent)
      receipts.create_or_find_by!(gmail_message_id: id)
    end
end
