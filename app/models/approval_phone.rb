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
  validates :number, format: { with: Agent::PHONE_NUMBER, message: "should be a 10-digit Canadian or US cell number" }
  # Texts reach only US and Canadian cells: none given with another country's code (+44, +65), whatever its digits,
  # and no +1 one outside them (Agent::US_CA_AREA_CODES), as Jamaica's 876. Checked as a number is given (.ask,
  # .hold), never as a code is confirmed, so a phone kept from before stays as it was.
  validate :texted_here, if: -> { will_save_change_to_number? || will_save_change_to_code_sent_at? }

  NOT_A_CELL = "Use a 10-digit Canadian or US cell number."
  NOT_TEXTED = "We can text only US and Canadian cells for now. To ask about yours, write to %{support}."
  OTHER_COUNTRY = /\A\s*\+\s*(?!1)\d/
  # The box agreeing to texts beside the cell, as each caller names it. Optional: unticked,
  # the cell is still kept and confirmed, and she is texted only its code. Ticked is kept as when
  # (texts_agreed_at), per number: a new number agrees to nothing until ticked again, a new code to
  # the same one keeps it. Only true agrees; false, nil or anything else never does.
  attribute :text_consent, :boolean
  before_save :keep_texts_agreement

  scope :confirmed, -> { where.not(confirmed_at: nil) }

  # The phones (of those in scope) on `number`, however written (#on?).
  def self.matching(number) = all.select { it.on?(number) }

  # `workspace`'s people's phones on `number`, confirmed or not.
  def self.given_in(workspace, number) = where(user_id: workspace.memberships.select(:user_id)).matching(number) # tenancy-ok: her workspace's own people

  # Confirmed phones on `number` whose person is a member of `workspace`.
  def self.confirmed_in(workspace, number) = confirmed.includes(:user).given_in(workspace, number)

  # The one member of `workspace` who confirmed `number`; nil for none, and
  # for two or more, never the first found.
  def self.person_in(workspace, number)
    users = confirmed_in(workspace, number).map(&:user)
    users.sole if users.one?
  end

  # A new person's agent says hi once it can text them (Agent::Welcome).
  after_update_commit -> { WelcomeJob.perform_later(user, agent) }, if: -> { saved_change_to_confirmed_at? && confirmed? }
  # /setup's code box moves on by itself once the number is confirmed, typed or texted.
  after_update_commit -> { broadcast_refresh_to user, :setup }, if: -> { saved_change_to_confirmed_at? && confirmed? }

  # A fresh six-digit code for `number`, texted from `agent`, replacing any
  # number the person had before. False, with errors, for a number that isn't one.
  def self.ask(user, number, agent:, text_consent:)
    send_now = agent.texts_out?
    phone = find_or_initialize_by(user: user)
    phone.assign_attributes(number: number, agent: agent, text_consent: text_consent,
      code: (format("%06d", SecureRandom.random_number(1_000_000)) if send_now),
      code_sent_at: (Time.current if send_now), code_send_failed_at: nil, code_message_id: nil, attempts: 0, confirmed_at: nil)
    saved = transaction { phone.save.tap { phone.text_cards_on if it } }
    saved.tap { ApprovalPhoneCodeJob.perform_later(phone) if it && send_now }
  end

  # A mobile given while signing up, before the agent has a number to text
  # its code from: the code goes once it has one (text_held_code). The phone,
  # or nil for a number that isn't one.
  def self.hold(user, number, agent:, text_consent:)
    phone = find_or_initialize_by(user: user)
    phone.assign_attributes(number: number, agent: agent, text_consent: text_consent, code: nil,
      code_sent_at: Time.current, code_message_id: nil, attempts: 0, confirmed_at: nil)
    phone if transaction { phone.save.tap { phone.text_cards_on if it } }
  end

  # The box ticked, If I miss something picks Then text me (users.when_missed), so her cards are texted as the box's words
  # say (shared/_texts_box). She sees it, and can
  # change it, in Settings, Notifications. Unticked changes nothing: a cell not ticked is texted no card (ApprovalText.offered?).
  # Only her own choice: never the agent's, nor another owner's.
  def text_cards_on
    user.update!(when_missed: "text") if text_consent == true
  end

  # The mobile a person gives signing up (MobilesController, SignUp): an agent
  # with a number texts its code now; one without takes a spare and texts it
  # now (Agent::PhonePool#take_spare_number), or, with none, is ordered one
  # near the mobile (PhoneNumberOrder.near_mobile) and texts it then. False or
  # nil for a number that isn't one.
  def self.give(user, number, agent:, text_consent:)
    return ask(user, number, agent:, text_consent:) if agent.phone_number
    return unless (phone = hold(user, number, agent:, text_consent:))

    if agent.take_spare_number
      agent.texts_out? ? phone.text_held_code(agent) : phone.update!(code_sent_at: nil)
      phone
    else
      phone.tap { PhoneNumberOrder.near_mobile(agent, it.number) unless DurableAssistants::Telnyx.only? }
    end
  end

  # What the person who gave `number` is told when it isn't one we can text (SignUp, MobilesController,
  # Settings::ApprovalPhonesController); nil when it is.
  def self.refusal(number)
    phone = new(number:).tap(&:validate)
    if phone.errors.of_kind?(:number, :not_texted) then not_texted
    elsif phone.errors.include?(:number) then NOT_A_CELL
    end
  end

  def self.not_texted = format(NOT_TEXTED, support: DurableAssistants.config(:app, :support_address))

  def held? = code.nil? && !confirmed?

  # Sent by a screen with the code box (SetupsController, MobilesController), once the agent can send texts.
  # Never fires for someone who signed up without a code (code_sent_at nil).
  def text_held_code(agent)
    self.class.ask(user, number, agent:, text_consent: false) if held? && code_sent_at.present? && agent_id == agent.id && agent.texts_out?
  end

  # Whether sign-up/setup and Home should show the confirmation-code step: unconfirmed,
  # a code (or wait for a number) was started (code_sent_at present), and the agent
  # either is still waiting for a number or can send outbound texts now.
  def needs_code_step? = !confirmed? && code_sent_at.present? && (agent.phone_number.nil? || agent.texts_out?)

  def confirmed? = confirmed_at.present?

  def texts_agreed? = texts_agreed_at.present?

  # Whether this is the cell `number` names, however written. Matched here, in Ruby, never by where(number:): that
  # lookup carries the plain number too (unencrypted rows are still read), and the debug log would keep it.
  def on?(number) = self.number == self.class.normalize_value_for(:number, number)

  # Whether anything but its code may be texted to it first: confirmed, and the box ticked for this number. Unticked,
  # what would have been texted goes by email (Push::Audience, Conversation::AnswerBack); her own texts still reach her agent.
  def textable? = confirmed? && texts_agreed?

  # A text to `agent`'s number from the cell its owner gave it and hasn't
  # confirmed, with the code /setup shows to text (code_to_text): confirms that
  # cell as the code typed back does, within the same time and tries. Any six
  # digits in a text from that cell are a try, right or wrong. Only that
  # owner's own pending phone, never another person's holding the same cell.
  # True only when it confirmed.
  def self.confirm_by_text(agent, from:, body:)
    given = body.to_s[/(?<!\d)\d{6}(?!\d)/]
    # One person, one phone: hers, its cell matched under the lock (#confirm), never by where(number:).
    phone = given && find_by(user: agent.user, agent: agent, confirmed_at: nil)
    phone ? phone.confirm(given, texted: { agent:, from: }) : false
  end

  # The code typed back (or, `texted`, the one texted to the agent, with the
  # agent and sender): right, within CODE_LASTS and TRIES, confirms the number.
  # A texted one is checked again under the lock against the cell and agent as
  # they are now, so a new cell given meanwhile is neither confirmed nor charged.
  def confirm(given, texted: nil)
    with_lock do
      if confirmed? || code.blank? || code_sent_at.nil? || code_sent_at < CODE_LASTS.ago || attempts >= TRIES
        false
      elsif texted && (agent_id != texted[:agent].id || !on?(texted[:from]))
        false
      elsif increment!(:attempts) && !ActiveSupport::SecurityUtils.secure_compare(texted ? code_to_text : code, given.to_s.gsub(/\D/, ""))
        false
      else
        update!(confirmed_at: Time.current, code: nil, code_message_id: nil)
      end
    end
  end

  # One SMS (Voipms.sms?): an ask with the code must read whole. The approved words: the
  # install's name first, then her name where it fits one SMS, then the code. Over https, its last
  # line is the origin-bound one phones offer to autofill on that site, the one place the site is
  # named; a line that would take it past one SMS is left out, as off https. Plain GSM-7,
  # a straight apostrophe; past one SMS only with an install's name too long for one, and then whole.
  def code_text
    host = URI(DurableAssistants.config(:app, :url).to_s)
    app = DurableAssistants.config(:app, :name)
    words = "Your code is #{code}. Don't share it."
    line = "\n\n@#{host.host} ##{code}" if host.scheme == "https"
    texts = [ "#{app}: #{agent.name} here. #{words}#{line}", "#{app}: #{words}#{line}", "#{app}: #{agent.name} here. #{words}", "#{app}: #{words}" ]
    texts.uniq.find { DurableAssistants::Voipms.sms?(it) } || texts.last
  end

  # The code text as the agent's thread keeps it (ApprovalPhoneCodeJob): never its digits.
  def code_text_masked
    "A confirmation code, its digits masked: #{code_text.gsub(code, "•" * code.length)}"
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

  private
    def keep_texts_agreement
      if text_consent == true then self.texts_agreed_at = Time.current
      elsif will_save_change_to_number? && !will_save_change_to_texts_agreed_at? then self.texts_agreed_at = nil
      end
    end

    # As it was given, before its digits were kept: a + other than +1 is another country's.
    def texted_here
      return unless number_before_type_cast.to_s.match?(OTHER_COUNTRY) ||
        (number.to_s.match?(Agent::PHONE_NUMBER) && !number.first(3).in?(Agent::US_CA_AREA_CODES))

      errors.add(:number, :not_texted, message: self.class.not_texted)
    end
end
