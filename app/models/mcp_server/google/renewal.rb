# Direct Google calls share the committed result, not another caller's access.
# The claim columns are also used by rotating MCP OAuth, on different connectors.
# The proof binds the claim to this exact sign-in, including its token state.
class McpServer::Google::Renewal
  WAIT_SECONDS = 3
  CHECK_EVERY = 0.05
  CLAIM_LASTS = 2.minutes
  Error = DurableAssistants::Google::Error
  RETRY_AFTER_FAILURE = 5.minutes
  EXCHANGE_FAILURES = [ Error, *DurableAssistants::Google::MAY_HAVE_GONE, SocketError, SystemCallError,
    Timeout::Error, OpenSSL::SSL::SSLError, IOError ].freeze
  FAILED = "Google could not renew this sign-in. Reconnect the connector."

  def initialize(server, for_inbox:)
    @caller = server
    @workspace, @id, @kind, @thread_id = server.workspace, server.id, server.google, server.conversation_id
    @grant, @disabled_tools, @for_inbox = server.gmail_grant, server.disabled_tools, for_inbox
    @claim = "google:#{proof(server)}"
  end

  # An earlier 401 may have put even an unexpired token behind a claim.
  def pending?
    server = current
    return true if owns_claim?(server) || failed_claim?(server) || committed?(server)
    changed! unless same_sign_in?(server)
    false
  rescue ActiveRecord::RecordNotFound
    changed!
  end

  def call(&exchange)
    server = authorized_current
    case claim(server)
    when :leader then refresh(server, &exchange)
    when :wait then wait_for_renewal
    when :failed then raise Error, FAILED
    end

    server = authorized_current
    return publish_to_caller if committed?(server)
    raise Error, "Google sign-in is being renewed; try again in a few seconds." if owns_claim?(server) && in_flight?(server)
    changed! unless owns_claim?(server) || failed_claim?(server)
    raise Error, FAILED
  rescue ActiveRecord::RecordNotFound
    changed!
  end

  private
    def current = McpServer.uncached { @workspace.mcp_servers.find(@id) }

    # Scoped Gmail replies check the same connector instance after their thread read.
    def publish_to_caller
      @caller.reload
      changed! unless committed?(@caller) && usable?(@caller)
      @caller
    end

    def claim(server)
      server.with_lock do
        next :ready if committed?(server)
        changed! unless same_sign_in?(server)
        next :wait if owns_claim?(server)
        next :failed if failed_claim?(server) && !retry_due?(server)

        server.update!(refresh_claim: @claim, refresh_claimed_at: Time.current)
        :leader
      end
    end

    def refresh(server)
      authorization = McpServer::Authorization.new(server)
      tokens = authorization.tokens
      renewed = exchange_tokens(server, authorization, tokens) { yield authorization, tokens }
      settle(server, oauth_tokens: renewed, refresh_claim: committed_claim(server, renewed), refresh_claimed_at: nil)
      Rails.logger.info "Google connector #{@id} renewed its token"
    end

    def exchange_tokens(server, authorization, tokens)
      changes = yield
      if changes["access_token"].is_a?(String) && changes["access_token"].present? && changes["expires_in"].to_s.match?(/\A[1-9]\d*\z/)
        return authorization.token_attributes(tokens.merge(changes))
      end

      raise Error, "Google did not return a usable access token."
    rescue DurableAssistants::Google::GrantRefused
      if @grant || @for_inbox
        settle(server, refresh_claimed_at: nil)
        raise
      end
      reject_sign_in(server, tokens)
    rescue *EXCHANGE_FAILURES => failure
      # A failed exchange never sends another request. Leave the old token
      # fenced; only a later call can claim another exchange after the delay.
      settle(server, refresh_claim: "#{failed_prefix}#{Time.current.to_i}", refresh_claimed_at: nil)
      log_exchange_failure(failure)
      raise Error, FAILED, cause: failure
    end

    # Clear only the refused grant; an unconditional sign-out can erase its replacement.
    def reject_sign_in(server, tokens)
      settle(server, oauth_tokens: nil, refresh_claim: nil, refresh_claimed_at: nil, sign_in_needed: true, refresh_error: "Google needs a new sign-in.")
      @caller.reload
      Rails.logger.warn "McpServer #{@id} needs a new sign-in; it held #{tokens&.dig('refresh_token').present? ? 'a' : 'no'} refresh token"
      raise Error, "#{server.name} needs the person to sign in again, on its Connectors page. Tell them; don't retry until they have.", cause: nil
    end

    def settle(server, **changes)
      server.with_lock do
        changed! unless owns_claim?(server)
        server.update!(**changes)
      end
    end

    def wait_for_renewal
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + WAIT_SECONDS
      loop do
        server = current
        break unless owns_claim?(server) && in_flight?(server)
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        break unless remaining.positive?

        sleep [ CHECK_EVERY, remaining ].min
      end
    end

    def in_flight?(server) = server.refresh_claimed_at&.after?(CLAIM_LASTS.ago)
    def owns_claim?(server) = server.refresh_claim == @claim && same_sign_in?(server)
    def same_sign_in?(server) = "google:#{proof(server)}" == @claim

    # A separate marker carries the completion time. An old live claim or a
    # claim left by a crashed worker has no such proof and is never reclaimed.
    def failed_prefix = "#{@claim}:failed:"
    def failed_claim?(server) = server.refresh_claim&.start_with?(failed_prefix) && same_sign_in?(server)

    def retry_due?(server)
      failed_at = server.refresh_claim.delete_prefix(failed_prefix)
      failed_at.match?(/\A[0-9]{1,12}\z/) && failed_at.to_i <= RETRY_AFTER_FAILURE.ago.to_i
    end

    def log_exchange_failure(failure)
      diagnostic = failure.diagnostic if failure.is_a?(DurableAssistants::Google::RefreshError)
      category = EXCHANGE_FAILURES.find { |type| failure.is_a?(type) }
      Rails.logger.warn "Google renewal failed: #{diagnostic || "class=#{category.name}"}"
    end

    def committed?(server)
      server.refresh_claim == committed_claim(server, server.oauth_tokens) && server.signed_in? && !server.expired?
    end

    def committed_claim(server, tokens) = "#{@claim}:#{proof(server, tokens)}"

    def proof(server, tokens = server.oauth_tokens)
      GoogleAccountStart.digest("direct-google-renewal", [ server.id, server.workspace_id, server.user_id, server.conversation_id,
        server.url, server.oauth_scope, server.oauth_app, server.oauth_client, server.gmail_grant, tokens ].to_json)
    end

    def authorized_current
      McpServer.uncached do
        server = @grant ? current_bound_search_connector : current
        changed! unless server.google == @kind && server.signed_in? && server.gmail_grant == @grant
        changed! unless usable?(server)
        server
      end
    end

    # The inbox's own switch, not the connector's tool switches, governs copying.
    def usable?(server)
      !server.authorized_by_header? && (@for_inbox || (server.enabled? && server.disabled_tools == @disabled_tools))
    end

    def current_bound_search_connector
      changed! if @for_inbox
      thread = @workspace.conversations.find(@thread_id)
      server = McpServer::Google.offered_connector(thread, @id, McpServer::GmailGrant::SEARCH)
      changed! unless server&.gmail_granted_to?(thread)
      server
    end

    def changed! = raise(Error, "Google sign-in changed during renewal")
end
