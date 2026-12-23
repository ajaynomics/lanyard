# The first agent's hello by email (Agent::Welcome): how to reach it, her setup page (/setup), where everything to
# connect is, Google's warning explained beside its button, and which signs in someone signed out first, and the account rep where the install
# names one (APP__ACCOUNT_REP_NAME), reached at the support address.
class WelcomeMailer < ApplicationMailer
  def welcome(user, agent)
    @agent = agent
    # Sent as they sign up (SignUp), before the code is typed: it asks for the code first,
    # only when a code was sent or is waiting on a number (omitted for unregistered Telnyx numbers).
    @code_due = user.approval_phone&.needs_code_step? == true
    # No number was free, so no code has gone yet (ApprovalPhone#text_held_code). Not code_sent_at: hold sets it too.
    @code_held = @code_due && user.approval_phone.held?
    # Signed up self-serve with no cell kept (a cell outside +1 once was, as setups/show says): her number
    # is on, but there is no cell to text a code or hello to.
    @no_cell = agent.workspace.self_serve? && user.approval_phone.nil? && agent.phone_label.present? && agent.email_address.present?
    @first = Agent::Welcome.new(user, agent).first_name
    # What she picked first as she signed up (SignUp#intake), as the dropped hello text said it.
    @pick = Array(agent.intake&.dig("take_first")).first&.downcase_first
    options = agent.workspace.brand.url_options
    @setup = setup_url(**options)
    # Her thread's own Gmail to sign in to, for the person.
    @google = agent.conversation&.mcp_servers&.any? { it.google == :gmail && GoogleAccountStart.may_issue?(it, by: user) }
    @rep, @support = DurableAssistants.config(:app, :account_rep_name).presence, DurableAssistants.config(:app, :support_address)
    # From her own address, the way AgentMailer#invitation sends hers: through her own account where it works, else her
    # workspace's server or the install's. Never her address here where her account is her only one; then the install's From.
    own = agent.mail_account if agent.own_mail?
    from = own&.from || (email_address_with_name(agent.email_address, agent.name) if agent.email_address && !agent.mail_primary?)
    mail to: user.email, subject: "I'm #{agent.name}, your new assistant", **{ from: from }.compact,
      delivery_method_options: own&.delivery_options || agent.workspace.mail_domain&.delivery_options
  end
end
