# A verified email the access list (ACCESS__EMAILS) turned away at sign-in,
# kept once for admins to read (/admin/waitlist).
class WaitlistEntry < ApplicationRecord
  validates :email, presence: true, length: { maximum: 254 }

  # Kept once however often they try; the unique index settles a race. Nil
  # for an email it can't keep, which is then not set up here. Each install
  # admin is told once, when it is first kept.
  def self.add(email)
    entry = new(email: email.to_s.strip.downcase)
    return unless entry.valid?

    create_or_find_by!(email: entry.email).tap { it.tell_admins if it.previously_new_record? }
  end

  def tell_admins
    return unless WaitlistMailer.delivers?

    DurableAssistants.config(:access, :admins, default: []).each { WaitlistMailer.joined(self, it).deliver_later }
  end

  # An admin's Let in: they may sign in from now, and are emailed once. The
  # row lock settles two presses at once, as Agent::Welcome#email does.
  def admit!
    return unless with_lock { admitted_at.nil? && update!(admitted_at: Time.current) }

    WaitlistMailer.admitted(self).deliver_later if WaitlistMailer.delivers?
  end
end
