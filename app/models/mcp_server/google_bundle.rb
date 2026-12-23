# One Google sign-in for Gmail, Calendar and Drive at once, on the install's
# Google app. It asks for the gallery's scopes for all three
# (config/connectors.yml), nothing more, and connects only the services whose
# every scope Google granted: one the person unticks at Google stays
# unconnected. Each service granted is the person's own connector in the
# workspace, the one they have on the install's app if they have one, else a new
# one from the gallery, and it keeps the grant's tokens as its own, renewing
# alone. Signing out of one leaves the others signed in; signing out of the last
# ends the grant at Google (McpServer::GoogleRevocation, GoogleGrantRevokeJob).
#
# The sign-in in progress waits in the person's session, which only their
# browser holds, rather than on a connector: no connector is made for a service
# until Google grants it. Its PKCE verifier is derived from the state, never kept.
class McpServer::GoogleBundle
  KINDS = %i[ gmail calendar drive ].freeze
  LABELS = { gmail: "Gmail", calendar: "Google Calendar", drive: "Google Drive" }.freeze
  LASTS = 15.minutes
  SESSION_KEY = :google_bundle
  Grant = DurableAssistants::Google::AccountGrant

  UNAVAILABLE = "This install has no Google app of its own, so Google can’t be connected here."
  CANCELLED = "You cancelled signing in to Google, so nothing was connected. You can connect it again here any time."
  NONE_GRANTED = "Google didn’t give access to Gmail, Google Calendar or Google Drive, so nothing was connected."
  FAILED = "Could not sign in to Google, so nothing was connected. Try again."
  NOTHING_TAKEN = "Nothing was connected from that Google sign-in."

  # Google's answer may leave out a service the person unticked, never add a scope this did not ask for.
  class PartialGrant < Grant
    private
      def valid_scopes?(returned) = (self.class.scope_names(returned) - self.class.scope_names(@scope)).empty?
  end

  attr_reader :workspace

  def return_to_setup? = @return_to_setup

  # Which of the three Google services `user` already has signed in within `workspace`.
  def self.connected_kinds(user, workspace)
    return [] unless user && workspace
    signed = workspace.mcp_servers.global.where(user: user).select { it.google && !it.gmail_grant? && it.signed_in? }.map(&:google)
    KINDS.select { signed.include?(it) }
  end

  # The sign-in `session` holds for this `state`, once: nil for any other, one
  # expired, or one whose workspace the person has left.
  def self.claim(session, state, user:)
    started = session[SESSION_KEY]
    return unless started.is_a?(Hash) && started["state"].is_a?(String) && state.is_a?(String) &&
      ActiveSupport::SecurityUtils.secure_compare(started["state"], state)

    session.delete(SESSION_KEY)
    workspace = user.workspaces.find_by(id: started["workspace_id"]) if started["expires_at"].to_i > Time.current.to_i
    new(user, workspace, state: state, return_to_setup: started["return_to_setup"] == true) if workspace
  end

  def self.verifier(state)
    key = Rails.application.key_generator.generate_key("google-bundle/pkce", 32)
    Base64.urlsafe_encode64(OpenSSL::HMAC.digest("SHA256", key, state), padding: false)
  end

  def initialize(user, workspace, state: nil, return_to_setup: false)
    @user, @workspace, @state, @return_to_setup = user, workspace, state, return_to_setup == true
  end

  # Google's sign-in page, which the person is sent to with sign_in_query: the address is always this one.
  SIGN_IN_PAGE = Grant::AUTHORIZE

  # The query for Google's sign-in page (SIGN_IN_PAGE); the sign-in waits in `session` until Google sends the person back.
  def sign_in_query(session, return_to_setup: false)
    state = SecureRandom.urlsafe_base64(32)
    query = URI(grant.authorization_url(state: state, verifier: self.class.verifier(state))).query
    session[SESSION_KEY] = {
      "state" => state,
      "workspace_id" => @workspace.id,
      "expires_at" => LASTS.from_now.to_i,
      "return_to_setup" => (return_to_setup == true)
    }
    query
  end

  # Completes the sign-in with Google's redirect back: the connectors it signed in.
  def finish(callback_params)
    params = callback_params.to_h.stringify_keys
    case params["error"]
    when nil then nil
    when "access_denied" then raise McpServer::Unreachable, CANCELLED
    else raise McpServer::Unreachable, format(McpServer::SIGN_IN_BLOCKED, name: "Google", app: DurableAssistants.config(:app, :name))
    end
    raise McpServer::Unreachable, FAILED unless answered?(params)

    # No network inside the transaction.
    tokens = grant.exchange(code: params["code"], verifier: self.class.verifier(@state))
    kinds = granted_kinds(tokens["scope"])
    taken = kinds.any? ? take(kinds, tokens) : []
    return taken if taken.any?

    end_unused_grant(tokens)
    raise McpServer::Unreachable, kinds.any? ? NOTHING_TAKEN : NONE_GRANTED
  rescue DurableAssistants::Google::Error
    raise McpServer::Unreachable, FAILED
  end

  private
    # Each granted service's connector signed in with the grant: all of them, or none.
    def take(kinds, tokens)
      McpServer.transaction do
        kinds.filter_map { connector_for(it) }.each { it.take_google_grant(tokens, scope: scope(it.google)) }
      end
    rescue ActiveRecord::RecordInvalid, McpServer::Unreachable => problem
      Rails.error.report(RuntimeError.new("Google bundle save failed (#{problem.class.name})"), handled: true,
        context: { workspace_id: @workspace.id, user_id: @user.id })
      []
    end

    # A grant nothing took ends at Google as a sign-out's does, through the same checks, never revoked here
    # directly: Google keeps one grant per account and app, so it stays while another of the person's connectors
    # on this app, or another person's on the same account, still holds it (GoogleGrantRevokeJob).
    def end_unused_grant(tokens)
      unsaved = McpServer.new(**McpServer.gallery_attributes(KINDS.first), workspace: @workspace, user: @user, oauth_tokens: tokens)
      GoogleGrantRevokeJob.perform_later(GoogleGrantRevokeJob.seal(unsaved))
    end
    def grant = PartialGrant.new(client: client, scope: KINDS.flat_map { scope(it).split }.uniq.join(" "), redirect_uri: McpServer.redirect_uri)

    # The install's Google app, as each connector made here reads it (McpServer#instance_client).
    def client = McpServer.new(oauth_app: "google").instance_client || raise(McpServer::Unreachable, UNAVAILABLE)

    def scope(kind) = McpServer.gallery_attributes(kind).fetch(:oauth_scope)

    def granted_kinds(returned)
      granted = Grant.scope_names(returned)
      KINDS.select { (Grant.scope_names(scope(it)) - granted).empty? }
    end

    # Before RFC 9207's `iss` check: a code, and Google as the issuer where one is named.
    def answered?(params)
      params["code"].is_a?(String) && params["code"].match?(/\A[!-~]{1,4096}\z/) &&
        (!params.key?("iss") || params["iss"] == Grant::ISSUER)
    end

    # Theirs on the install's app, which this grant's tokens renew with. One on
    # their own app renews with that app, so it is left as it is.
    def connector_for(kind)
      mine = @workspace.mcp_servers.global.where(user: @user).select { it.google == kind && !it.gmail_grant? }
      mine.find(&:on_instance_app?) || (@workspace.mcp_servers.create!(**McpServer.gallery_attributes(kind), user: @user, name: free_name(kind)) if mine.empty?)
    end

    # Names are the workspace's: another member's Gmail may be "gmail" already.
    def free_name(kind)
      [ kind.to_s, *(2..9).map { "#{kind}_#{it}" } ].find { !@workspace.mcp_servers.global.exists?(name: it) } || kind.to_s
    end
end
