# Signing up on one card, on an install that has it (APP__SIGN_UP_CARD), in
# place of the username page: what to call their starter, the person's name,
# the email the provider verified, their cell, their street address (which places
# them: PhoneNumberOrder::Place.from_address) and the two agreements, each required. Saved, they have the
# username they picked, offered from their name and checked as the username page checks it (or, on a card that
# sent none, one from their email: User::EmailHandle), the times they agreed, and
# their cell given to their starter as the mobile page gives it
# (ApprovalPhone.give), or, outside the US and Canada, kept nowhere: texts
# reach only +1 mobiles, so they work with their agent by email. Their starter
# takes the name, and its address starts with it at their username
# (Agent#name_at_sign_up!). Either way its welcome email goes now
# (Agent::Welcome). Nothing is saved, held or ordered until all of it is
# there and both agreements are ticked. The business, its kind, what to take
# first and what to know on day one are optional: what is given goes on the
# starter (Agent#intake) and into its instructions, and its hello offers to
# start with the first pick.
class SignUp
  include ActiveModel::Model
  include ActiveModel::Attributes

  AGENT_NAME_LIMIT = 30
  ADDRESS_LIMIT = 200
  KINDS = [ "Trades and construction", "Health and wellness", "Shop or bakery", "Home and yard services", "Something else entirely" ]
  TAKE_FIRST = [ "Answering client texts", "Chasing quotes", "Scheduling", "Keeping clients posted", "Supplier follow-ups", "Invoice night (please)" ]

  attribute :agent_name, :string
  attribute :name, :string
  attribute :email, :string
  attribute :username, :string
  attribute :number, :string
  attribute :address, :string
  attribute :emergency_notice, :boolean, default: false
  attribute :terms, :boolean, default: false
  attribute :business_name, :string
  attribute :business_kind, :string
  attribute :take_first, default: -> { [] }
  attribute :day_one, :string

  attr_reader :user

  validate :agent_named, :name_given, :email_theirs, :username_free, :number_a_free_cell, :address_given, :both_ticked

  # A cell given with a country code other than +1.
  ABROAD = /\A\s*\+\s*[2-9]/

  def self.on? = DurableAssistants.config(:app, :sign_up_card) == true

  # Who signs up on the card rather than claiming a username (Authentication#start_session_for, SignUpsController):
  # someone new, with a starter to give their cell to, whose cell isn't confirmed yet.
  def self.for?(user) = on? && user.username.nil? && user.starter.present? && !user.approval_phone&.confirmed?

  # The card starts with the starter's name and the name and email the provider gave; a sent card has what was sent, but for
  # a name the account already has, which is shown and never asked again.
  def initialize(user, attributes = {})
    @user = user
    super(attributes)
    self.agent_name = user.starter&.name if agent_name.nil?
    self.name = user.name if user.named?
    self.email = user.email if email.nil?
    self.username = user.username_suggestions.first if attributes.empty?
  end

  def save
    return false unless valid?

    accepted_at, tries = Time.current, 0
    begin
      User.transaction do
        user.update!(name: name.strip.first(User::NAME_LIMIT), username: username || User::EmailHandle.new(user.email).username, address: address.squish.first(ADDRESS_LIMIT),
          emergency_notice_accepted_at: accepted_at, terms_accepted_at: accepted_at)
        user.starter.name_at_sign_up!(agent_name)
        user.starter.update!(intake: intake, instructions: "#{user.starter.instructions.rstrip}\n\n#{brief}\n") if intake.any?
        abroad? || ApprovalPhone.give(user, number, agent: user.starter) || raise(ActiveRecord::Rollback)
      end
    rescue ActiveRecord::RecordNotUnique
      # Another took the same username at the same moment: one they picked comes back to the card, taken, as
      # on the username page. Any other clash (her address, say), or a username from their email, goes again,
      # to the next free one. What the rolled-back try wrote is read again, so the next writes it all.
      user.reload
      if username && User.where.not(id: user.id).exists?(username: User.normalize_value_for(:username, username)) # tenancy-ok: usernames are unique across the install
        errors.add(:username, :taken, message: "@#{User.normalize_value_for(:username, username)} is taken")
        return false
      end
      raise if (tries += 1) > 2
      retry
    end.tap { Agent::Welcome.new(user, user.starter).email if it }
  end

  def abroad? = number.to_s.match?(ABROAD)

  # Only picks the card offers, in its order: the first is what her hello offers to start with (Agent::Welcome).
  def intake
    { "business_name" => business_name.to_s.squish.first(100), "business_kind" => (business_kind if business_kind.in?(KINDS)),
      "take_first" => TAKE_FIRST & Array(take_first), "day_one" => day_one.to_s.strip.first(2000) }.compact_blank
  end

  private
    BRIEF = { "business_name" => "Their business", "business_kind" => "Kind of business", "take_first" => "Take these first",
      "day_one" => "What to know on day one" }

    # Her first brief: what they told her, under her instructions.
    def brief
      [ "## What #{name.squish} told you as they hired you", *intake.map { |key, said| "- #{BRIEF[key]}: #{Array(said).join(", ")}" } ].join("\n")
    end

    def agent_named
      if agent_name.blank?
        errors.add(:agent_name, :blank, message: "Give her a name, or keep Jane.")
      elsif agent_name.squish.length > AGENT_NAME_LIMIT
        errors.add(:agent_name, :too_long, message: "Keep it to 30 characters or less.")
      end
    end

    # As the username page checks it (User), and said as it says it: the username, then what is wrong with it.
    def username_free
      return if username.nil?
      user.username = username
      user.validate
      user.errors.messages_for(:username).each { errors.add(:username, :invalid, message: "@#{user.username} #{it}") }
    ensure
      user.restore_attributes([ :username ]) unless username.nil?
    end

    def name_given
      errors.add(:name, :blank, message: "We need your name for the offer.") if name.blank?
    end

    # The email is the one the provider verified, shown and never changed here: it decides who they are, and what an
    # admin's or an owner's email reaches (User#admin?). Any other sent instead is not one to check.
    def email_theirs
      if email.blank?
        errors.add(:email, :blank, message: "Enter your email.")
      elsif !email.strip.match?(URI::MailTo::EMAIL_REGEXP) || !email.strip.casecmp?(user.email)
        errors.add(:email, :invalid, message: "Check your email address.")
      elsif User.where(email: user.email).where.not(id: user.id).exists? # tenancy-ok: an email names one account install-wide
        errors.add(:email, :taken, message: "That email already has an account. Sign in instead.")
      end
    end

    # A cell another person has confirmed is theirs (ApprovalPhone#confirm); one only held, never confirmed, is not,
    # so typing someone's number can't keep them from signing up.
    def number_a_free_cell
      cell = ApprovalPhone.new(number: number)
      if number.blank?
        errors.add(:number, :blank, message: "Enter your cell number.")
      elsif abroad?
        errors.add(:number, :invalid, message: "Use a 10-digit Canadian or US cell number.") unless number.gsub(/\D/, "").length.between?(7, 15)
      elsif cell.tap(&:validate).errors.include?(:number)
        errors.add(:number, :invalid, message: "Use a 10-digit Canadian or US cell number.")
      end
    end

    def address_given
      errors.add(:address, :blank, message: "Enter your street address.") if address.blank?
    end

    def both_ticked
      %i[ emergency_notice terms ].each do |box|
        errors.add(box, :accepted, message: "Tick both boxes to continue.") unless public_send(box)
      end
    end
end
