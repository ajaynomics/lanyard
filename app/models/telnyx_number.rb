# One of the install's Telnyx numbers (TELNYX__POOL) and the messaging profile
# of its own it was given (Telnyx.give_profile, by bin/rails telnyx:profiles),
# so a STOP to it blocks that number alone, not every number on a shared
# profile. Kept with the number, never an agent: whoever takes the number next
# keeps its opt-outs, as a voip.ms spare passes on its STOP list
# (PhoneNumberOrder#hand_stops_to). Deliberately global: the install's own numbers.
class TelnyxNumber < ApplicationRecord
  validates :number, format: Agent::PHONE_NUMBER, uniqueness: true
  validates :messaging_profile_id, presence: true

  scope :unregistered, -> { where(registered_at: nil) }

  # Whether `number` has its profile: the only Telnyx number an agent may be
  # given (Agent.number_ready?).
  def self.ready?(number) = exists?(number: number.to_s)

  # Whether `number` has been attached to the approved 10DLC campaign (telnyx:register).
  # Outbound texts and confirmation codes from a Telnyx number wait for this.
  def self.registered?(number) = where.not(registered_at: nil).exists?(number: number.to_s)
end
