class Agent::GmailInbox::Source
  # Gmail gave a history page token it gave before (#read): followed, it would give the same pages forever.
  class RepeatedPageToken < StandardError; end

  # Tries that count against one email (#settle_failed) before it is left in Gmail.
  TRIES = 5
  # Failures that may be an outage, with no email through, before the read stops.
  OUTAGE = 3
  # The email itself is what was wrong: no outage, and nothing that would stop any other, fails like these.
  ITS_OWN = [ DurableAssistants::Google::GmailInbox::Unreadable, Conversation::ImagesRefused, Conversation::Submission::TooLarge,
    Conversation::Submission::Conflict, Mail::Field::ParseError ].freeze
  # Never one email's own trouble: the sign-in, or the owner's newer choice, ends the read at once.
  ENDS_THE_READ = [ DurableAssistants::Google::Unauthorized, McpServer::SignInNeeded, ActiveRecord::StaleObjectError ].freeze

  TRANSIENT = [ DurableAssistants::Google::Error, DurableAssistants::PiDurable::Client::Error ].freeze

  def initialize(inbox, agent:, connector:)
    @inbox, @agent, @connector = inbox, agent, connector
    @failed, @came_through = {}, false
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

      page_token, seen, failed_before = nil, Set.new, []
      loop do
        return unless permitted?

        page = gmail.history(@inbox.history_id, page_token: page_token)
        # Those that failed before wait for every page's others, so they never keep one from being tried.
        again, fresh = page.message_ids.partition { tries.key?(it) }
        failed_before.concat(again)
        fresh.each { |id| take(gmail, id) }
        return unless permitted?
        page_token = page.next_page_token
        unless page_token
          failed_before.each { |id| take(gmail, id) }
          settle_failed(gmail)
        end
        break @inbox.update!(history_id: page.history_id) unless page_token
        raise RepeatedPageToken, "Gmail inbox #{@inbox.id}: history page token repeated" unless seen.add?(page_token)
      end
    rescue DurableAssistants::Google::GmailInbox::ExpiredHistory => problem
      Rails.logger.warn("Gmail inbox #{@inbox.id}: history expired; starting at the current history ID")
      Rails.error.report(problem, handled: true, severity: :warning, context: { gmail_inbox_id: @inbox.id, agent_id: @agent.id })
      @inbox.update!(history_id: baseline) if permitted?
    end

    # One email that fails holds up none of the others: it is tried again at the next read (#settle_failed).
    def take(gmail, id)
      return if receipts.exists?(gmail_message_id: id)
      deliver(gmail, id)
    rescue DurableAssistants::Google::NotFound
      # Deleted for good since Gmail listed it.
    rescue *ENDS_THE_READ
      raise
    rescue StandardError => problem
      @failed[id] = problem
      settle_failed(gmail) if !@came_through && @failed.values.count { !its_own?(it) } >= OUTAGE
    end

    # A try counts against an email where the email is what was wrong (ITS_OWN). Any other failure may be an outage, so it
    # counts only where another email came through in this same read. At TRIES it is left in Gmail, its receipt kept so it
    # isn't read again; short of that its problem is raised, and the read stays here.
    def settle_failed(gmail)
      counted = @failed.to_h { |id, problem| [ id, tries[id].to_i + (@came_through || its_own?(problem) ? 1 : 0) ] }
      given_up, again = counted.partition { |_, count| count >= TRIES }
      leave_in_gmail(gmail, @failed.extract!(*given_up.map(&:first))) if given_up.any?
      Rails.cache.write(tries_key, tries.except(*counted.keys).merge(again.to_h), expires_in: 1.day)
      raise @failed[again.first.first] if again.any?
    end

    # invalid_request: refused before it is kept, as a Message-ID too long for her thread is (Submission.prepare).
    def its_own?(problem)
      ITS_OWN.any? { problem.is_a?(it) } || (problem.is_a?(DurableAssistants::PiDurable::Client::Error) && problem.category == "invalid_request")
    end

    # Her chat is told first: while it can't be, none is given up on.
    def leave_in_gmail(gmail, problems)
      tell_not_copied(problems.keys, problems.keys.filter_map { gmail.arrived_at(it) })
      problems.each do |id, problem|
        receipts.create_or_find_by!(gmail_message_id: id)
        Rails.error.report(RuntimeError.new("Gmail message left in Gmail after #{TRIES} tries (#{problem.class.name})"), handled: true,
          severity: :warning, context: { gmail_inbox_id: @inbox.id, agent_id: @agent.id })
      end
    end

    def tell_not_copied(ids, times)
      days = times.minmax.compact.map { it.in_time_zone(@agent.time_zone).strftime("%-d %B") }.uniq
      from = " from #{days.join(" to ")}" if days.any?
      said = ids.one? ? "One email#{from} couldn’t be read, so it wasn’t copied. It’s still in your Gmail." :
        "#{ids.size} emails#{from} couldn’t be read, so they weren’t copied. They’re still in your Gmail."
      @agent.conversation.note(said, from: "your inbox", via: "Gmail", about: [ @inbox.id, *ids ])
    end

    def tries = @tries ||= Rails.cache.read(tries_key).to_h
    def tries_key = "gmail_inbox/#{@inbox.id}/tries"
    def receipts = @inbox.receipts.where(mailbox: @inbox.mailbox)

    def deliver(gmail, id)
      return unless permitted?

      message = gmail.raw_message(id)
      return if message.label_ids.include?("SENT")

      mail = Mail.new(message.body)
      return if Array(mail.from).any? { it.casecmp?(@inbox.mailbox) }
      return unless permitted?

      fallback = Digest::SHA256.hexdigest([ @inbox.mailbox, id ].to_json)
      ReceivedMail.new(mail, message_id: mail.message_id.presence || "#{fallback}@gmail.invalid", source: :gmail).deliver_to(@agent)
      @came_through = true
      receipts.create_or_find_by!(gmail_message_id: id)
    end
end
