# Make it mine: its owner assigns it to one person who has signed in
# here, recorded in agents.assignee_id, in a shared workspace of its own.
# Self-serve shares only so (Workspace::Invitation).
module Agent::Assignable
  extend ActiveSupport::Concern

  included do
    belongs_to :assignee, class_name: "User", optional: true
  end

  def assign_to(email, by:)
    person = Workspace::Invitation.new(email: email).invitee
    errors.clear
    errors.add(:base, assign_refusal(person, email, by:)) and return false if assign_refusal(person, email, by:)

    transaction do
      unless own_shared_workspace? && others.none?
        destination = Workspace.make(name: name, owner: by, source: workspace)
        raise ActiveRecord::Rollback unless move_to(destination, by:, assigning: true)
        destination.update!(payer: by.personal_workspace)
      end
      workspace.memberships.create!(user: person, role: "member")
      exclude_gmail_connectors
      update!(assignee: person)
      return true
    end
    false
  end

  def unassign(by:)
    return false unless owned_by?(by) && assignee

    transaction do
      workspace.memberships.find_by(user: assignee)&.destroy!
      update!(assignee: nil)
    end
    true
  end

  def take(by:)
    errors.clear
    if (problem = take_refusal(by))
      errors.add(:base, problem)
      return false
    end

    giver = workspace.owner
    transaction do
      workspace.memberships.find_by!(user: by).take_ownership
      Agent::Unlink.new(self, from: giver).unlink!
      # An inbox on anyone's connector but the taker's is one they can't use.
      reload_gmail_inbox&.then { it.destroy! unless it.mcp_server.user_id == by.id }
      update!(assignee: nil, taken_at: Time.current)
      workspace.update!(payer: by.personal_workspace)
    end
    true
  end

  private
    def own_shared_workspace? = !workspace.personal? && workspace.agents.where.not(id: id).none?

    def others = workspace.members.where.not(id: workspace.owner)

    def solo_handover?(by) = own_shared_workspace? && others.where.not(id: by).none?

    def assign_refusal(person, email, by:)
      if !owned_by?(by) then "Only #{workspace.owner} can assign #{name}."
      elsif AiGateway.own_gateway_only?(workspace) then "#{name} can’t be assigned while this office uses its own AI gateway."
      elsif person.nil? || !Admission.admits?(person.email) then "#{email.to_s.strip} hasn’t signed in here yet. Once they have, assign #{name} again."
      elsif person == by then "#{name} is yours already."
      elsif assignee then "#{name} is assigned to #{assignee} already. Unassign them first."
      end
    end

    def take_refusal(by)
      linked = mail_accounts.map { "#{workspace.owner}’s #{it.address} mailbox" } +
        calendar_servers.map { "#{workspace.owner}’s calendar at #{URI(it.url).host}" }
      if by.nil? || by != assignee then "Only the person #{name} is assigned to can make it theirs."
      elsif !solo_handover?(by) then "#{name} can’t be yours yet, because its workspace has other people or agents in it. Ask #{workspace.owner} to move them out first."
      elsif !own_plan?(by) then "Once you’ve connected your own plan, you can make #{name} yours."
      elsif linked.any? then "#{linked.first} is linked to #{name}. Ask #{workspace.owner} to remove it first."
      elsif vault_listing? then "Remove the saved sign-ins in #{name}’s password manager first."
      end
    rescue DurableAssistants::Passbolt::Error
      "#{name}’s password manager couldn’t be checked, so it stays #{workspace.owner}’s for now. Try again later."
    end

    def vault_listing?
      [ self, workspace ].select { it.passbolt_private_key.present? }.any? { DurableAssistants::Passbolt.sign_ins(it).any? }
    end

    def own_plan?(person)
      kinds = Credential.kinds_for(model)
      kinds.any? && [ person, person.personal_workspace ].compact.any? { it.credentials.exists?(kind: kinds) }
    end

    # No Gmail connector of the giver's reaches an assigned agent.
    def exclude_gmail_connectors
      workspace.mcp_servers.where(conversation_id: [ nil, *conversations.ids ]).select { it.google == :gmail }.each do |connector|
        connector.gmail_reply_grants.delete_all
        if connector.gmail_grant?
          next if connector.gmail_grant["revoked_at"]
          connector.clear_gmail_grant!(connector.gmail_grant.except("email", "granted_at").merge("revoked_at" => Time.current.iso8601))
        else
          connector.google_account_starts.delete_all
          connector.update!(enabled: false, oauth_tokens: nil, oauth_pending: nil, oauth_state: nil)
        end
      end
    end
end
