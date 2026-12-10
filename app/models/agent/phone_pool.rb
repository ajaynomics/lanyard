module Agent::PhonePool
  extend ActiveSupport::Concern

  included do
    # A self-serve agent with no number yet: the pool or an order still owes it one (PhoneNumberSweepJob).
    scope :waiting_for_number, -> { where(phone_number: nil).joins(:workspace).where(workspaces: { self_serve: true }) }

    after_create :assign_pool_number, if: -> { workspace.self_serve? && phone_number.nil? }
    # After the pool: a new agent still without a number may be ordered one, once its person is ready.
    after_create_commit :order_number, if: -> { phone_number.nil? && PhoneNumberOrder.on? && ready_for_number? }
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

    number = PhoneNumberOrder.take_spare(self)
    ActiveRecord.after_all_transactions_commit { PhoneNumberOrderJob.perform_later(nil, nil) } if PhoneNumberOrder.on?
    return claim_pool_number(number) if number

    Rails.logger.info "Agent #{id}: no spare number; one is ordered for it"
    false
  end

  private
    def assign_pool_number
      pool = DurableAssistants.config(:voipms, :pool, default: []).map(&:to_s).grep(Agent::PHONE_NUMBER).uniq
      return if pool.any? { claim_pool_number(it) }

      Rails.logger.info "Agent #{id}: phone pool is #{pool.empty? ? "empty" : "exhausted"}"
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

    def claim_pool_number(number)
      return false if Agent.exists?(phone_number: number) # tenancy-ok: a number can belong to only one agent across the install

      # The unique index decides who wins. A savepoint lets a lost claim try
      # the next number without rolling back the new agent.
      # update_column, not update!: in a self-serve workspace the pool is the only path that sets a number, which the model refuses (#842).
      Agent.transaction(requires_new: true) { update_column(:phone_number, number) }
    rescue ActiveRecord::RecordNotUnique
      self.phone_number = nil
      clear_attribute_changes([ :phone_number ])
      false
    end
end
