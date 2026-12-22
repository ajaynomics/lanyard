# Mail to an agent's address in the install's catch-all box goes to its
# thread (ReceivedMail). Mail that names no agent reaches no one: it is
# marked bounced, with one line in the log, naming the message's id and how
# many of its addresses were at which domain, and nothing goes back to its
# sender. The install's admins see it (Admin::AgentsController). Mail that
# names an agent goes to it, never to the one a contact is routed to
# (Workspace::ContactRoute). Mail to an
# agent another has replaced goes to that one instead (Agent#mail_to_agent).
# A reply in a thread an agent started from an address it has since changed
# still reaches it (#replied_to). An agent's own mailbox elsewhere is read
# apart and never routed (Agent::MailAccount::Inbox).
#
# An agent whose own account is its only address (Agent#mail_primary?) takes
# nothing here: its mail is turned away with one line in the log, naming the
# agent and nothing of the message, and kept like any other. Turned off, the
# next mail reaches it again. So is mail to an agent whose owner hasn't yet
# signed the sign-up card (SignUp): it starts nothing until they have. That
# mail, and mail from an agent to its own address, named an agent, so is not
# bounced. Mail the sidecar refuses as a conflict for any agent it names
# (Conversation::Submission::Conflict) is failed, never marked delivered.
class AgentsMailbox < ApplicationMailbox
  def process
    return unrouted if named.none?
    received = ReceivedMail.new(mail, message_id: inbound_email.message_id)
    conflicts = agents.filter_map do |agent, addressed|
      received.deliver_to(agent, addressed, named: true)
      nil
    rescue Conversation::Submission::Conflict => conflict
      conflict
    end
    # Every other agent it names has it first; then the mail fails (ReceivedMail#deliver_to).
    raise conflicts.first if conflicts.any?
  end

  private
    # A +tag names its agent as the plain address does: name+receipts@ is name@.
    # The envelope recipient of a catch-all box is in Delivered-To or
    # X-Original-To when the message itself names someone else (Bcc). Each
    # as [name, domain].
    def addresses
      @addresses ||= (Array(mail.to) + Array(mail.cc) + %w[ Delivered-To X-Original-To ].flat_map { Array(mail.header[it]).map(&:value) })
        .filter_map { it.to_s.downcase.strip[/\A[^@\s<]+@[^@\s>]+\z/]&.sub(/\+[^@]*@/, "@") }.uniq.map { aliased(it).split("@", 2) }
    end

    # The agents the mail names, whether or not they take it.
    #
    # An address names its agent at its workspace's own domain or at the
    # install's (Workspace::MailDomain): its name is unique across the
    # install, and another workspace's domain names nothing of it.
    def named
      @named ||= begin
        replied = replied_to(addresses.map { it.join("@") })
        # marco.maya@: Marco, made by Maya (Agent#email_address).
        by_handle = addresses.map(&:first).uniq.index_with { Agent.addressed_by_handle(it) }.compact
        Agent.where(email_name: addresses.map(&:first).uniq).or(Agent.where(id: replied + by_handle.values.map(&:id))).includes(:mail_to_agent, :mail_account, workspace: :mail_domain).to_a # tenancy-ok: an address names its agent, whoever owns it
          .select { |agent| agent.id.in?(replied) || addresses.any? { |name, domain| (by_name?(agent, name) || by_handle[name] == agent) && reached_at?(agent, domain) } }
      end
    end

    # An agent another has replaced passes its mail on, one step, and is not
    # woken (Agent#mail_to_agent). Each agent that takes the mail, with the
    # agents it came through, if any.
    def agents
      sender = mail.from&.first.to_s.downcase
      named.reject { turned_away?(it) }.reject { [ it, it.mail_to_agent ].compact.any? { it.email_address == sender } }
        .group_by { it.mail_to_agent || it }.transform_values { |agents| agents.select(&:mail_to_agent) }
    end

    # Its status only: bounce_with would send mail back.
    def unrouted
      at = addresses.group_by(&:last).map { |domain, those| "#{those.size} #{"address".pluralize(those.size)} at #{domain}" }
      Rails.logger.info("Email #{inbound_email.id} not delivered: it names no agent (#{at.to_sentence.presence || "no address"})")
      bounced!
    end

    # Agents whose own sent mail this answers (In-Reply-To or References),
    # sent from the very address it now goes to. An address its owner has
    # since changed (Agents::EmailAddressesController) takes no new mail, but
    # a thread the agent started from it still reaches it. Each agent's own
    # sent mail alone: never another's.
    def replied_to(addresses)
      ids = (Array(mail.in_reply_to) + Array(mail.references)).uniq
      return [] if ids.empty?
      Agent.joins(:dispatches).where(dispatches: { provider_id: ids, sender: addresses }).distinct.pluck(:id) # tenancy-ok: its Message-ID names the agent that sent it
    end

    # An address the install gives an agent (DurableAssistants::Email.aliases),
    # as that agent's own address here, so it is taken, refused or turned away
    # as that is. One naming no agent is left as it is, and reaches no one.
    # tenancy-ok: the alias names one agent by its install-unique email name,
    # as its own address at the install's domain already does.
    def aliased(address)
      name = DurableAssistants::Email.aliases[address] or return address
      return "#{name}@#{DurableAssistants::Email.domain}" if Agent.exists?(email_name: name) # tenancy-ok: as above
      Rails.logger.info("Email to #{address} not delivered: its alias names no agent (#{name})")
      address
    end

    # Its email_name names it unless that is its name alone in a self-serve workspace, where only the name with the
    # handle does (Agent.addressed_by_handle). In an ordinary one every address it had still reaches it (Agent#email_name).
    def by_name?(agent, name) = name == agent.email_name && (name.include?(".") || !agent.workspace.self_serve?)

    def reached_at?(agent, domain) = domain.in?([ agent.workspace.agents_mail_domain, DurableAssistants::Email.domain ].compact)

    def turned_away?(agent)
      if agent.mail_primary?
        Rails.logger.info("Email to agent #{agent.id}'s address here not delivered: it uses only its own mail account")
      elsif agent.user && SignUp.for?(agent.user)
        Rails.logger.info("Email to agent #{agent.id}'s address here not delivered: its owner hasn't signed the sign-up card")
      else
        return false
      end
      true
    end
end
