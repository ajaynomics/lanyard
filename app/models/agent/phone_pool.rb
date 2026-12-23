module Agent::PhonePool
  extend ActiveSupport::Concern

  included do
    # A self-serve agent with no number yet: the pool or an order still owes it one (PhoneNumberSweepJob).
    scope :waiting_for_number, -> { where(phone_number: nil).joins(:workspace).where(workspaces: { self_serve: true }) }

    # Only once its person is ready for one: a sign-in alone holds none of the pool (take_spare_number takes it at the card).
    after_create :assign_pool_number, if: -> { workspace.self_serve? && phone_number.nil? && ready_for_number? }
  end

  # A number costs money and can't be given back, so a self-serve agent,
  # whose person signed themselves up, is ordered one or given a spare only
  # once they have given a mobile and, where the install has the sign-up
  # card (SignUp), signed it: never at sign-in or for a starter alone (agent
  # 22 on a live install, 8 Dec 2026). A team's or a listed person's agent is
  # ready as it is made. Read fresh, as the card saves both in one
  # transaction; every order checks it as it runs (PhoneNumberOrder.for),
  # so a job queued earlier buys nothing.
  def ready_for_number?
    return true unless workspace.self_serve?

    ApprovalPhone.exists?(user_id:) && (!SignUp.on? || User.where(id: user_id).where.not(terms_accepted_at: nil).exists?) # tenancy-ok: this agent's own person
  end

  # A number bought for this agent (PhoneNumberOrder), set as the pool sets
  # one. False when another agent has it.
  # Once it has one, it texts a new person the code held for it
  # (ApprovalPhone#text_held_code), whether or not /setup is open, and says
  # hi to one whose mobile is confirmed (Agent::Welcome).
  def take_ordered_number(number)
    claim_pool_number(number).tap do |taken|
      next unless taken && user

      user.approval_phone&.text_held_code(self)
      WelcomeJob.perform_later(user, self)
    end
  end

  # A spare bought ahead (PhoneNumberOrder.take_spare), given at once, so a
  # person signing up is texted their code from it without waiting for a buy.
  # The next spare is ordered either way, once this take is committed, so the
  # refill never sees it still spare. False, and logged, with none to give.
  def take_spare_number
    return false unless ready_for_number?
    return true if assign_pool_number

    if DurableAssistants::Telnyx.only?
      ask_for_number_by_hand
      return false
    end

    number = PhoneNumberOrder.take_spare(self)
    ActiveRecord.after_all_transactions_commit { PhoneNumberOrderJob.perform_later(nil, nil) } if PhoneNumberOrder.on?
    return claim_pool_number(number) if number

    if PhoneNumberOrder.on?
      Rails.logger.info "Agent #{id}: no spare number; one is ordered for it"
    else
      ask_for_number_by_hand
    end
    false
  end

  # Said once to the install's alert list (ALERTS__EMAILS) when ordering is
  # off and no spare is left: a person is waiting on a number given by hand.
  class NumberNeeded < StandardError; end

  # A number an admin gives this agent from the console, landing as an
  # order's does (PhoneNumberOrder#finish): its call routing updated to
  # VOIPMS__HAND_ROUTING when configured, its texts turned on at the
  # install's callback, so replies reach it, and any spare row of it taken
  # out of the pool, so no later sign-up is given it; then taken as an
  # ordered number is (#take_ordered_number). Anything but ten digits, a
  # number another agent has, or an install with no callback is refused, loudly.
  def take_number_by_hand(number)
    number = number.to_s
    raise ArgumentError, "A number by hand is ten digits, area code first, like 6505550142" unless number.match?(Agent::PHONE_NUMBER)
    raise ArgumentError, "#{number} is another agent's" if Agent.where.not(id:).exists?(phone_number: number) # tenancy-ok: a number belongs to one agent install-wide
    # A Telnyx number's calls and texts are set in Telnyx (docs/phone.md): voip.ms doesn't hold it.
    # It is given only once it has its own profile (Agent.number_ready? says why).
    if DurableAssistants::Telnyx.number?(number)
      raise ArgumentError, "#{number} has no Telnyx messaging profile of its own yet: run bin/rails telnyx:profiles CONFIRM=yes first" unless Agent.number_ready?(number)
    else
      callback = PhoneNumberOrder.sms_callback or raise ArgumentError, "Set VOIPMS__SMS_TOKEN (32 characters or more) and APP__URL first"
      routing = DurableAssistants::Voipms.setting(:hand_routing)
      DurableAssistants::Voipms.route_calls(number, routing:) if routing
      DurableAssistants::Voipms.enable_sms(number, callback:)
    end
    PhoneNumberOrder.taken_by_hand(number, self)
    take_ordered_number(number) or raise ArgumentError, "#{number} is another agent's"
  end

  private
    # Once per agent while the cache keeps it; a lost entry tells again, never no one.
    def ask_for_number_by_hand
      return unless Rails.cache.write("number_by_hand/#{id}", true, unless_exist: true)

      message = "Agent #{id} needs a number assigned by hand"
      Rails.logger.warn "#{message}: ordering is off and no spare is left"
      Rails.error.report NumberNeeded.new(message), handled: true, severity: :warning
      DurableAssistants.config(:alerts, :emails, default: []).each { AlertMailer.number_needed(self, to: it).deliver_later }
    end

    # True with a number from the install's pools: a Telnyx spare (telnyx.pool)
    # with its own profile first (claim_pool_number), then voip.ms's (voipms.pool).
    # With no Telnyx numbers ready, voip.ms's alone.
    def assign_pool_number
      voipms_pool = DurableAssistants::Telnyx.only? ? [] : DurableAssistants.config(:voipms, :pool, default: [])
      pool = [ *DurableAssistants::Telnyx.pool, *voipms_pool ].map(&:to_s).grep(Agent::PHONE_NUMBER).uniq
      return true if pool.any? { claim_pool_number(it) }

      Rails.logger.info "Agent #{id}: phone pool is #{pool.empty? ? "empty" : "exhausted"}"
      false
    end

    # One ordered near the person, where the request came from (PhoneNumberOrder).
    # A person still signing up is asked for their mobile first, for one near it.
    def order_number
      if user && user.username.nil?
        PhoneNumberOrder.later(self, Current.place, wait: PhoneNumberOrder::MOBILE_WAIT)
      else
        PhoneNumberOrder.later(self, Current.place)
      end
    end

    # False for a Telnyx number with no profile of its own: Agent.number_ready?, the rule
    # the model's validation keeps, which update_column below skips.
    def claim_pool_number(number)
      return false unless Agent.number_ready?(number)
      return false if Agent.exists?(phone_number: number) # tenancy-ok: a number can belong to only one agent across the install

      # The unique index decides who wins. A savepoint lets a lost claim try
      # the next number without rolling back the new agent.
      # update_column, not update!: in a self-serve workspace the pool is the only path that sets a number, which the model refuses (#842).
      # So who texted that number STOP is taken here too, as saving one does (Agent).
      Agent.transaction(requires_new: true) do
        update_columns(
          phone_number: number,
          phone_number_assigned_at: Time.current,
          texts_stopped: stops_now | PhoneNumberOrder.take_stops(number)
        )
      end
    rescue ActiveRecord::RecordNotUnique
      self.phone_number = nil
      self.phone_number_assigned_at = nil
      clear_attribute_changes([ :phone_number, :phone_number_assigned_at ])
      false
    end
end
