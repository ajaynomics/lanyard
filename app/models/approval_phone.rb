# A person's mobile number for approvals by text (ApprovalText): theirs once
# they type back the code one of their agents texted it, from the agent's own
# number. One person, one confirmed phone. A number may belong to several
# people; a text from it is read within the assistant's own workspace
# (.person_in).
class ApprovalPhone < ApplicationRecord
  CODE_LASTS = 10.minutes
  TRIES = 3

  belongs_to :user
  # The agent whose number texted the code, and texts the confirmation.
  belongs_to :agent

  normalizes :number, with: -> { it.gsub(/\D/, "").sub(/\A1(?=\d{10}\z)/, "").presence }
  self.filter_attributes += %i[ number code ]
  # After normalizes, so an exact lookup by a reply's number finds it (content_encryption_test).
  encrypts_content :number, deterministic: true
  encrypts :code, support_unencrypted_data: false
  validates :number, format: { with: Agent::PHONE_NUMBER, message: "should be a 10-digit Canadian or US mobile number" }

  scope :confirmed, -> { where.not(confirmed_at: nil) }
  # Confirmed rows for `number` whose person is a member of `workspace`.
  scope :confirmed_in, ->(workspace, number) { confirmed.where(number: number, user_id: workspace.memberships.select(:user_id)) }

  # The one member of `workspace` who confirmed `number`; nil for none, and
  # for two or more, never the first found.
  def self.person_in(workspace, number)
    users = confirmed_in(workspace, number).limit(2).map(&:user)
    users.sole if users.one?
  end

  # A new person's agent says hi once it can text them (Agent::Welcome).
  after_update_commit -> { WelcomeJob.perform_later(user, agent) }, if: -> { saved_change_to_confirmed_at? && confirmed? }
  # /setup's code box moves on by itself once the number is confirmed, typed or texted.
  after_update_commit -> { broadcast_refresh_to user, :setup }, if: -> { saved_change_to_confirmed_at? && confirmed? }

  # A fresh six-digit code for `number`, texted from `agent`, replacing any
  # number the person had before. False, with errors, for a number that isn't one.
  def self.ask(user, number, agent:)
    phone = find_or_initialize_by(user: user)
    phone.assign_attributes(number: number, agent: agent, code: format("%06d", SecureRandom.random_number(1_000_000)),
      code_sent_at: Time.current, attempts: 0, confirmed_at: nil)
    phone.save.tap { ApprovalPhoneCodeJob.perform_later(phone) if it }
  end

  # A mobile given while signing up, before the agent has a number to text
  # its code from: the code goes once it has one (text_held_code). The phone,
  # or nil for a number that isn't one.
  def self.hold(user, number, agent:)
    phone = find_or_initialize_by(user: user)
    phone.assign_attributes(number: number, agent: agent, code: nil, code_sent_at: Time.current, attempts: 0, confirmed_at: nil)
    phone if phone.save
  end

  # The mobile a person gives signing up (MobilesController, SignUp): an agent
  # with a number texts its code now; one without takes a spare and texts it
  # now (Agent::PhonePool#take_spare_number), or, with none, is ordered one
  # near the mobile (PhoneNumberOrder.near_mobile) and texts it then. False or
  # nil for a number that isn't one.
  def self.give(user, number, agent:)
    return ask(user, number, agent:) if agent.phone_number
    return unless (phone = hold(user, number, agent:))

    agent.take_spare_number ? phone.text_held_code(agent) : phone.tap { PhoneNumberOrder.near_mobile(agent, it.number) }
  end

  def held? = code.nil? && !confirmed?

  # Sent by a screen with the code box (SetupsController, MobilesController), once the agent has its number.
  def text_held_code(agent)
    self.class.ask(user, number, agent:) if held? && agent_id == agent.id && agent.phone_number
  end

  def confirmed? = confirmed_at.present?

  # A text to `agent`'s number from the cell its owner gave it and hasn't
  # confirmed, with the code /setup shows to text (code_to_text): confirms that
  # cell as the code typed back does, within the same time and tries. Any six
  # digits in a text from that cell are a try, right or wrong. Only that
  # owner's own pending phone, never another person's holding the same cell.
  # True only when it confirmed.
  def self.confirm_by_text(agent, from:, body:)
    given = body.to_s[/(?<!\d)\d{6}(?!\d)/]
    phone = given && find_by(user: agent.user, agent: agent, number: from, confirmed_at: nil)
    phone ? phone.confirm(given, texted: { agent:, from: }) : false
  end

  # The code typed back (or, `texted`, the one texted to the agent, with the
  # agent and sender): right, within CODE_LASTS and TRIES, confirms the number.
  # A texted one is checked again under the lock against the cell and agent as
  # they are now, so a new cell given meanwhile is neither confirmed nor charged.
  def confirm(given, texted: nil)
    with_lock do
      if confirmed? || code.blank? || code_sent_at < CODE_LASTS.ago || attempts >= TRIES
        false
      elsif texted && (agent_id != texted[:agent].id || number != self.class.normalize_value_for(:number, texted[:from]))
        false
      elsif increment!(:attempts) && !ActiveSupport::SecurityUtils.secure_compare(texted ? code_to_text : code, given.to_s.gsub(/\D/, ""))
        false
      else
        update!(confirmed_at: Time.current, code: nil)
      end
    end
  end

  # One text, never parts (Voipms.parts): a part with the code that comes late
  # or alone must still read whole. Over https, its last line is the
  # origin-bound one phones offer to autofill on that site. Her name goes
  # first where it fits one SMS; a host too long for one is left out.
  def code_text
    host = URI(DurableAssistants.config(:app, :url).to_s)
    text = "Your #{host.host} code is #{code}. Don't share it."
    text += "\n\n@#{host.host} ##{code}" if host.scheme == "https"
    [ "#{agent.name} here. #{text}", text, "Your sign-up code: #{code}. Don't share it." ]
      .find { it.length <= DurableAssistants::Voipms::SMS_LIMIT }
  end

  # The code /setup offers to text the agent when ours didn't arrive: six
  # other digits, made from the texted code with the app's secret, so the code
  # on the screen proves nothing typed into the box; only the texted one does.
  def code_to_text
    return unless code
    key = Rails.application.key_generator.generate_key("approval_phone/code_to_text", 32)
    made = OpenSSL::HMAC.digest("SHA256", key, "#{id}:#{code}").unpack1("N") % 1_000_000
    format("%06d", made == code.to_i ? (made + 1) % 1_000_000 : made)
  end

  def label = "(#{number[0, 3]}) #{number[3, 3]}-#{number[6, 4]}"
end
