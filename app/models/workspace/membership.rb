# A person in a workspace. Its managers, its one owner and its admins, invite
# people and remove members; only the owner removes an admin, makes someone an
# admin or a member, hands the workspace on or deletes it. Otherwise everyone
# uses the workspace alike.
#
# A member may name one of the workspace's agents as their only outbound
# contact (sole_contact): then no other agent of it sends to their address or
# number, nor mails them its cards (Tool#contact_refusal,
# Conversation::Notifiable). It binds this workspace's agents alone. The app
# knows a person by their email; the number they give here is how it knows
# their texts.
class Workspace::Membership < ApplicationRecord
  belongs_to :workspace
  belongs_to :user
  belongs_to :sole_contact, class_name: "Agent", optional: true
  has_many :notification_preferences, class_name: "Agent::NotificationPreference", dependent: :delete_all, inverse_of: :membership

  enum :role, %w[ owner admin member ].index_by(&:itself)

  normalizes :phone_number, with: -> { Workspace::Contact.normalize(it) || it.strip.presence }
  self.filter_attributes += %i[ phone_number ]

  encrypts_content :phone_number

  validates :user, uniqueness: { scope: :workspace }
  validates :role, uniqueness: { scope: :workspace, message: "is taken: a workspace has one owner" }, if: :owner?
  validates :phone_number, format: { with: /\A\d{10}\z/, message: "should be a ten-digit North American number" }, allow_nil: true
  validate :sole_contact_in_workspace

  def manages? = owner? || admin?

  # Managers remove a member, only the owner an admin, and anyone may leave; nobody removes the owner.
  def removable_by?(person)
    !owner? && (person == user || (admin? ? person == workspace.owner : workspace.managed_by?(person)))
  end

  def set_notification_preference!(agent, enabled)
    preferences = notification_preferences.where(agent: agent)
    if enabled.nil?
      preferences.delete_all
    else
      preferences.first_or_initialize.update!(enabled: enabled)
    end
  end

  # The workspace's one owner becomes a member, and this person its owner. One
  # at a time, as its one-owner index asks.
  def take_ownership
    transaction do
      workspace.memberships.owner.where.not(id: id).each { it.update!(role: "member") }
      update!(role: "owner")
    end
  end

  # An "Always" lets the workspace's agents act unasked on the word of the
  # person who gave it, so it goes with them, in the same transaction (#40, decision 2).
  after_destroy { workspace.permissions.where(granted_by: user).destroy_all }
  after_destroy { workspace.agents.where(assignee: user).update_all(assignee_id: nil) }
  before_update -> { notification_preferences.delete_all }, if: -> { will_save_change_to_workspace_id? || will_save_change_to_user_id? }

  after_update :pause_gmail_inboxes, if: -> { saved_change_to_role?(from: "owner") }
  after_update :revoke_conversation_gmail_reply_grants, if: -> { saved_change_to_role?(from: "owner", to: "member") }
  after_update :revoke_saved_sign_in_grants, if: -> { saved_change_to_role?(from: "owner") }
  after_destroy :pause_gmail_inboxes
  after_destroy :revoke_saved_sign_in_grants, if: :owner?

  # Their address and number, as Workspace::Contact compares them.
  def contacts = Workspace::Contact.all([ user.email, phone_number ])

  # Whether this agent of the workspace may reach them by address or number.
  def hears_from?(agent) = sole_contact_id.nil? || sole_contact_id == agent.id

  # What an agent told no is told: whom to go through.
  def refusal = "#{user} hears only from #{sole_contact} in #{workspace}, so nothing was sent. Go through #{sole_contact} instead."

  # A signed stream name never expires, so a removed person's open pages are
  # closed; on reconnecting, the workspace's lists refuse them (WorkspaceStreamsChannel).
  after_destroy_commit { ActionCable.server.remote_connections.where(current_user: user).disconnect }
  # Who is in its workspace's organization on Concourse, and who owns it (ConcourseSyncJob).
  after_create_commit { workspace.sync_concourse }
  after_update_commit(if: :saved_change_to_role?) { workspace.sync_concourse }
  after_destroy_commit(unless: :destroyed_by_association) { workspace.sync_concourse }

  private
    def pause_gmail_inboxes
      workspace.gmail_inboxes.enabled.where(enabled_by_id: user_id).update_all(enabled: false, paused_reason: "The workspace owner changed.", updated_at: Time.current)
    end

    # A conversation reply grant is the departing owner's choice, not the successor's.
    def revoke_conversation_gmail_reply_grants
      # DISTINCT must not compare the connector's JSON columns; name is needed for its order.
      workspace.mcp_servers.where.not(conversation_id: nil).joins(:gmail_reply_grants).select(:id, :name).distinct.each do |connector|
        connector.gmail_reply_grants.delete_all
      end
    end

    def revoke_saved_sign_in_grants
      workspace.saved_sign_in_grants.where(grantor_id: user_id).delete_all
    end

    def sole_contact_in_workspace
      errors.add(:sole_contact, "must be one of #{workspace}'s agents") if sole_contact && sole_contact.workspace_id != workspace_id
    end
end
