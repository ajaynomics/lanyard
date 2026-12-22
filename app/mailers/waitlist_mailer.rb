# "You’re in", to an email an admin let in from the waitlist (WaitlistEntry#admit!), and to each install admin,
# who is waiting (WaitlistEntry.add).
class WaitlistMailer < ApplicationMailer
  def admitted(entry)
    @url, @email = sign_in_url(**Brand.install.url_options), entry.email
    @rep, @support = DurableAssistants.config(:app, :account_rep_name).presence, DurableAssistants.config(:app, :support_address)
    mail to: entry.email, subject: "You’re in"
  end

  def joined(entry, admin)
    @email, @url = entry.email, admin_waitlist_url(**Brand.install.url_options)
    mail to: admin, subject: "On the waitlist: #{entry.email}"
  end
end
