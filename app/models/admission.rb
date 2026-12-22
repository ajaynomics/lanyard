# Who may use the app: anyone whose email the provider has verified, each into a
# self-serve workspace of their own unless a shared workspace invited them,
# whose limits hold what their agents can do (sign-up is open to
# anyone). An install that lists emails (ACCESS__EMAILS) lets in only those
# and people invited to a shared workspace once an install admin approves, or
# let in from its waitlist (WaitlistEntry#admitted_at);
# taking someone off the list ends their access at their next request. An
# install that serves one person
# (owner) lets in only that person: anyone else would sign in as them. Asked
# at sign-in, on every request and when a live connection opens.
class Admission
  def self.admits?(email)
    email.present? && (owner.nil? || email.to_s.casecmp?(owner)) && (emails.empty? || listed?(email) || invited?(email) || let_in?(email))
  end

  # Every install but a one-person or listed one signs anyone up, so a
  # workspace's invitation needs no admin's approval (Workspace#invite).
  def self.open_sign_up? = owner.nil? && emails.empty?

  # A list keeps whom it turns away on a waitlist (WaitlistEntry).
  def self.waitlist? = owner.nil? && emails.any?

  # Their own workspace is self-serve: on open sign-up unless an invitation
  # to a shared workspace let them in; on a listed install only when let in
  # from its waitlist, never for an email on the list itself (docs/deployments.md).
  def self.self_serve?(email) = open_sign_up? ? !invited?(email) : let_in?(email) && !listed?(email)

  # On the install's own list. Taking someone off it ends their access at
  # their next request, whether or not they have an account.
  def self.listed?(email) = emails.include?(email.to_s.downcase)

  def self.emails = DurableAssistants.config(:access, :emails, default: [])

  # Let in from the waitlist by an admin; undoing it refuses them again.
  def self.let_in?(email) = owner.nil? && WaitlistEntry.where.not(admitted_at: nil).exists?(email: email.to_s.downcase)

  # Not in an install that serves one person, where everyone admitted signs in as them.
  def self.invited?(email) = owner.nil? && Workspace.admits?(email.to_s.downcase)

  # The person the install serves, whom every admitted person signs in as
  # (User.sign_in!). Nil, the default, gives each person their own.
  def self.owner = DurableAssistants.config(:access, :owner, default: nil).presence

  # Admitted and also on the admins list: may change what every person's agents
  # share, the model accounts. Everyone else is an ordinary user.
  def self.admin?(email)
    admits?(email) && DurableAssistants.config(:access, :admins, default: []).include?(email.to_s.downcase)
  end
end
