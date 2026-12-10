# The signed offer identifies at most one member. Rechecks can withhold that
# identity but cannot pick a different member or upgrade a stranger.
class Agent::VoiceCall::Caller
  attr_reader :stage, :member

  def self.resolve(workspace, numbers, assertion:)
    return new(:missing) if numbers.empty?
    return new(:multiple) unless numbers.length == 1
    return new(:unparseable) unless (number = numbers.first)
    return new(assertion) unless assertion == :verified

    match(workspace, number)
  end

  def self.current(call)
    workspace = call.reload.agent&.workspace
    return new unless workspace && workspace.id == call.matched_workspace_id &&
      call.matched_membership_id && call.caller_assertion_digest.present?

    member = workspace.memberships.where(updated_at: ..call.created_at).find_by(id: call.matched_membership_id)
    number = VoiceOffer::CallerNumber.parse(member&.phone_number)
    return new unless number

    current = match(workspace, number)
    return new unless current.member&.id == member.id && current.member.updated_at <= call.created_at

    current
  end

  def initialize(stage = :stranger, member = nil)
    @stage, @member = stage, member
  end

  def verified? = member.present?
  def name = member&.user&.name&.squish

  def references
    { matched_workspace_id: member&.workspace_id, matched_membership_id: member&.id }
  end

  def self.match(workspace, number)
    # The incoming number never goes through SQL or its logs.
    ids = workspace.memberships.pluck(:id, :phone_number).filter_map do |id, saved|
      id if VoiceOffer::CallerNumber.parse(saved)&.e164 == number.e164
    end
    return new(:no_match) if ids.empty?
    return new(:ambiguous) unless ids.one?

    member = workspace.memberships.find_by(id: ids.first)
    member && Admission.admits?(member.user.email) ? new(:verified, member) : new(:not_admitted)
  end
  private_class_method :match
end
