# The private, metadata-only exchange for a normal saved-password fill. Rails
# pins the vault item; the authenticated sidecar proves the screen it checked.
# Neither the approval form nor the tool arguments supply the grant's scope.
class Invocation::SavedSignIn
  CHOICE = "saved_sign_in".freeze
  PROOF_WITHIN = 2.minutes
  STALE = "The saved sign-in or its tracked screen changed, so nothing was filled. Open the sign-in page with visit_website and ask again.".freeze
  SCREEN_TOKEN = /\A[\w-]{1,128}\z/
  FRAME_TOKEN = %r{\A[\w-]{1,128}/[\w-]{1,128}\z}
  TOOL = Tool::SignInWithSavedPassword
  VAULT = DurableAssistants::Passbolt

  def initialize(invocation)
    @invocation = invocation
  end

  def eligible?
    @invocation.tool_name == TOOL.tool_name && @invocation.call_arguments.fetch("step", "sign_in") == "sign_in" &&
      !@invocation.call_arguments.key?("password_fields")
  end

  def start
    @invocation.update!(saved_sign_in_check: { "challenge" => SecureRandom.hex(32) }, expires_at: PROOF_WITHIN.from_now)
  end

  def expire
    fail_call unless @invocation.expires_at&.future?
  end

  def reply(request)
    if @invocation.agent.computer&.guest_screen_selected?
      return { status: "done", result: { error: TOOL::GUEST_LAUNCHER_UNAVAILABLE }, isError: true }
    end

    return @invocation.outcome unless check
    return request.key?("screenProof") ? verify(request) : prepare if @invocation.pending?

    outcome = @invocation.outcome
    if outcome[:fill] && check["targetDigest"]
      return { status: "done", result: { error: "The saved sign-in was already used. Ask to use it again." }, isError: true } if @invocation.result["filled"]
      outcome[:screenProof] = check["challenge"]
    end
    outcome
  end

  def pinned_card? = @invocation.answerable? && check&.key?("targetDigest")
  def offer? = pinned_card? && !@invocation.agent.assignee && !@invocation.agent.computer&.guest_screen_selected? && scope(check).present?
  def origin = check&.fetch("targetOrigin", nil)
  def item_name = check&.dig("candidate", "signIn")

  # Recheck sharing and the original metadata, outside a transaction. A
  # grant uses the owner session and the same recorded target as Allow once.
  def grant!(by:, verified_email:)
    raise Invocation::NotTheApprover unless SavedSignInGrant.owner_session?(@invocation.agent, by, verified_email)
    raise Invocation::Conflict unless offer?

    bound = check
    current_route = nil
    begin
      read_metadata(bound) { |current| current_route = current }
    rescue VAULT::Error => problem
      # This card cannot grant an item we cannot confirm is still shared.
      report_vault("grant metadata", problem)
    end
    stale = false
    @invocation.with_lock(requires_new: true) do
      agent = @invocation.agent
      raise Invocation::NotTheApprover unless SavedSignInGrant.owner_session?(agent, by, verified_email)
      raise Invocation::Conflict unless offer? && check == bound

      unless current_route && usable?(agent, bound) && current_route.call(agent)
        fail_call
        stale = true
        next
      end

      @invocation.approve!(by: by) do
        grant = agent.saved_sign_in_grants.find_or_create_by!(scope(bound)) do |new_grant|
          new_grant.assign_attributes(item_name: item_name, grantor: by)
        end
        grant.update!(item_name: item_name, grantor: by)
        @invocation.saved_sign_in_check = bind_grant(bound, grant)
      end
      raise Invocation::StaleApproval, STALE unless @invocation.succeeded?
    end
    raise Invocation::StaleApproval, STALE if stale
  end

  # Called with the invocation locked. No provider call runs under that lock.
  def finish_approved
    if usable?(@invocation.agent, check)
      finish
    else
      raise Invocation::StaleApproval, STALE if check["grant"]
      fail_call
    end
  end

  def redeem(screen_check:, proof:, target:)
    asked = Time.current
    bound = check
    return unless screen_check == TOOL::SCREEN_CHECK && valid_proof?(bound, proof)
    target = normalized_target(target)
    return unless target && Agent::Canonical.digest(target) == bound["targetDigest"] && redeemable?(bound, asked)

    current_route = nil
    secret = VAULT.screen_sign_in(@invocation.agent, bound.dig("candidate", "item"),
      expected_vault_user: bound.dig("candidate", "vaultUser")) do |metadata, server, route, current, vault_user|
      @invocation.reload
      current_route = current
      matches?(bound, metadata, server, route, vault_user) && redeemable?(bound, asked) && current.call(@invocation.agent)
    end
    return unless secret

    @invocation.with_lock do
      return unless redeemable?(bound, asked) && current_route.call(@invocation.agent)
      @invocation.update!(result: @invocation.result.merge("filled" => true))
    end
    secret
  rescue VAULT::MissingVaultUser => problem
    report_vault("redeem", problem)
    nil
  end

  private
    def check = @invocation.saved_sign_in_check

    def prepare
      started = check
      return challenge(started) if started["candidate"]

      agent = @invocation.agent
      screen = screen_identity(agent)
      return refuse_pending(started) unless screen
      item, server, vault_scope, current, vault_user = VAULT.screen_sign_in_choice(agent, @invocation.call_arguments.fetch("name"), include_vault_user: true)
      sites = item.addresses
      return refuse_pending(started) unless item.id.present? && sites.is_a?(Array) && sites.any? && sites.all?(String)

      metadata = { "id" => item.id, "name" => item.name, "uris" => sites }
      bound = started.merge("candidate" => { "signIn" => item.name, "site" => item.address, "sites" => sites, "item" => item.id,
        "binding" => TOOL.binding(server, metadata), "vaultScope" => vault_scope, "vaultUser" => vault_user }, "workspace" => agent.workspace_id, "screen" => screen)
      @invocation.with_lock do
        if @invocation.pending? && check == started
          usable?(@invocation.agent, bound) && current.call(@invocation.agent) ? @invocation.update!(saved_sign_in_check: bound) : fail_call
        end
      end
      @invocation.pending? ? challenge(check) : @invocation.outcome
    rescue VAULT::Error => error
      report_vault("prepare", error)
      refuse_pending(started, error.message)
    end

    def challenge(bound)
      { status: "screenSignIn", challenge: bound.fetch("challenge"), sites: bound.fetch("candidate").fetch("sites"), screenCheck: TOOL::SCREEN_CHECK }
    end

    def verify(request)
      started = check
      raise Invocation::Conflict unless started["candidate"] && valid_proof?(started, request["screenProof"])
      target = normalized_target(request["screenTarget"])
      return refuse_pending(started) unless request["screenCheck"] == TOOL::SCREEN_CHECK && target && saved_origins(started).include?(target["origin"])

      bound = started.merge("targetOrigin" => target["origin"], "targetDigest" => Agent::Canonical.digest(target))
      current_route = nil
      read_metadata(bound) { |current| current_route = current }
      @invocation.with_lock do
        if @invocation.pending? && check == started
          agent = @invocation.agent
          if @invocation.expires_at&.future? && current_route && usable?(agent, bound) && current_route.call(agent)
            grant = matching_grant(agent, bound)
            @invocation.saved_sign_in_check = grant ? bind_grant(bound, grant) : bound
            grant || unasked?(agent) ? finish : @invocation.update!(state: :awaiting_person, expires_at: Invocation::WAIT.from_now)
          else
            fail_call
          end
        end
      end
      reply({})
    rescue VAULT::Error => error
      report_vault("verify", error)
      refuse_pending(started, error.message)
    end

    def refuse_pending(started, message = STALE)
      @invocation.with_lock do
        fail_call(message) if @invocation.pending? && check == started
      end
      reply({})
    end

    def fail_call(message = STALE)
      @invocation.update!(state: :failed, error: message.to_s.truncate(1_000))
    end

    def finish
      candidate = check.fetch("candidate")
      result = candidate.slice("signIn", "site", "sites").merge("step" => "sign_in", "screenCheck" => TOOL::SCREEN_CHECK)
      # No legacy binding: an older sidecar cannot redeem a pinned fill.
      cleared_at = @invocation.approval&.created_at || Time.current
      @invocation.update!(state: :succeeded, result:, saved_sign_in_check: check.merge("clearedAt" => cleared_at.iso8601(6)))
    end

    def redeemable?(bound, asked)
      return false unless @invocation.succeeded? && check == bound && @invocation.result.is_a?(Hash) && !@invocation.result.key?("filled")
      return false unless bound["clearedAt"] && Time.iso8601(bound["clearedAt"]).after?(TOOL::FILL_WITHIN.ago) && asked.after?(TOOL::FETCH_WITHIN.ago)
      agent = @invocation.agent
      return false unless usable?(agent, bound)
      return @invocation.approval ? @invocation.approval.decision == "approve" : unasked?(agent) unless bound["grant"]

      grant = matching_grant(agent, bound)
      grant && grant.id == bound["grant"] && grant.grantor_id == bound["grantor"]
    end

    # Its workspace approves everything (Agent#allows?), read again now: no flag is kept, so a policy changed since
    # the call clears nothing. An assigned agent's fill keeps the
    # owner's card (Tool::VaultUse).
    def unasked?(agent) = !agent.assignee && @invocation.allowed_unasked?

    def bind_grant(bound, grant) = bound.merge("grant" => grant.id, "grantor" => grant.grantor_id)

    def scope(bound)
      candidate = bound.fetch("candidate")
      vault_scope = VAULT.screen_sign_in_grant_scope(candidate["vaultScope"], candidate["vaultUser"])
      return unless vault_scope

      { workspace_id: bound["workspace"], vault_scope:, vault_item_id: candidate["item"], saved_site_origin: bound["targetOrigin"] }
    end

    def matching_grant(agent, bound)
      return if agent.assignee
      grant_scope = scope(bound)
      return unless grant_scope

      owner = agent.workspace.owner
      return unless owner && Admission.admits?(owner.email)
      agent.saved_sign_in_grants.find_by(**grant_scope, grantor: owner)
    end

    def read_metadata(bound)
      VAULT.screen_sign_in_metadata(@invocation.agent, bound.dig("candidate", "item")) do |metadata, server, route, current, vault_user|
        yield current if matches?(bound, metadata, server, route, vault_user)
      end
    end

    def matches?(bound, metadata, server, route, vault_user)
      candidate = bound.fetch("candidate")
      return false if candidate.key?("vaultUser") && candidate["vaultUser"] != vault_user

      route == candidate["vaultScope"] && TOOL.binding(server, metadata) == candidate["binding"]
    end

    def usable?(agent, bound)
      agent.workspace_id == bound["workspace"] && screen_identity(agent) == bound["screen"] &&
        !agent.reserved_sign_in?(@invocation.call_arguments["name"]) && @invocation.tool_class == TOOL &&
        VAULT.screen_sign_in_route(agent) == bound.dig("candidate", "vaultScope")
    rescue VAULT::MissingVaultUser => problem
      report_vault("route check", problem, agent_id: agent.id)
      false
    end

    def screen_identity(agent)
      computer = agent.computer
      return unless computer&.screen? && !computer.held? && !agent.paused?
      [ computer.id, computer.provider, computer.name ]
    end

    def valid_proof?(bound, proof)
      proof.is_a?(String) && ActiveSupport::SecurityUtils.secure_compare(bound.fetch("challenge"), proof)
    end

    def normalized_target(target)
      return unless target.is_a?(Hash)
      site, tab, root, frames = target.values_at("origin", "tab", "root", "frames")
      return unless site.is_a?(String) && site == https_origin(site) && tab.is_a?(String) && SCREEN_TOKEN.match?(tab) &&
        root.is_a?(String) && FRAME_TOKEN.match?(root) && frames.is_a?(Array) && frames.size.in?(1..128) &&
        frames.all? { |frame| frame.is_a?(String) && FRAME_TOKEN.match?(frame) }
      { "origin" => site, "tab" => tab, "root" => root, "frames" => frames }
    end

    def saved_origins(bound) = bound.dig("candidate", "sites").filter_map { |address| https_origin(address) }

    # Use the browser's canonical HTTPS spelling for the proof. Any spelling
    # Ruby and the browser do not agree on is refused, not widened.
    def https_origin(address)
      site = address.strip
      return if site.empty? || site.match?(/\A[\/?#]|[\\\t\r\n]/)
      uri = URI.parse(site.match?(%r{\A[a-z][a-z0-9+.-]*://}i) ? site : "https://#{site}")
      return unless uri.scheme&.casecmp?("https") && uri.host.present? && !uri.userinfo && uri.port.in?(1..65_535) &&
        uri.host.match?(/\A(?:[a-z\d.-]+|\[[a-f\d:]+\])\z/i)
      "https://#{uri.host.downcase}#{":#{uri.port}" unless uri.port == 443}"
    rescue URI::Error
      nil
    end

    def report_vault(step, problem, agent_id: @invocation.agent.id)
      Rails.error.report(
        RuntimeError.new("Saved sign-in #{step} failed (#{problem.class.name})"),
        handled: true,
        severity: :warning,
        context: { invocation_id: @invocation.id, agent_id: agent_id }
      )
    end
end
