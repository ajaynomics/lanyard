# A self-serve workspace's first outbound attempt to each address or number.
# A provider may take a message before it answers, so reserve before sending.
# Keep the history when the cap is off so turning it on won't count old contacts.
class Workspace::OutboundContact < ApplicationRecord
  belongs_to :workspace

  LIMIT_REACHED = "Nothing was sent: this workspace has reached its daily limit for new recipients. You can still send to known recipients."

  def self.reserve(workspace, recipients)
    return (yield if block_given?) unless workspace.self_serve?

    keys = recipient_keys(workspace, recipients)
    workspace.with_lock do
      contacts = workspace.outbound_contacts
      new_keys = keys - contacts.where(recipient_key: keys).pluck(:recipient_key)
      if new_keys.any?
        now = Time.current
        limit = DurableAssistants.config(:app, :self_serve_daily_new_recipients)
        if limit && contacts.where(created_at: now.utc.beginning_of_day..).count + new_keys.length > limit
          raise Tool::Refusal, LIMIT_REACHED
        end
        new_keys.each { |key| contacts.create!(recipient_key: key, created_at: now) }
      end
      yield if block_given?
    end
  end

  # Compare contacts without keeping a second copy of the address or number.
  def self.recipient_keys(workspace, recipients)
    secret = Rails.application.key_generator.generate_key("self-serve outbound contacts", 32)
    recipients.map do |recipient|
      address = Workspace::Contact.normalize(recipient) || recipient.strip.downcase
      OpenSSL::HMAC.hexdigest("SHA256", secret, "#{workspace.id}:#{address}")
    end.uniq
  end
  private_class_method :recipient_keys
end
