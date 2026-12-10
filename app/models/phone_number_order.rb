# A phone number bought for a new agent that has none (Agent::PhonePool), in
# Canada, near the person: their mobile's area code, their city, their
# province, their time zone's, then the nearer zones' (Search), picked at
# random, with texts on. Each row is
# one order voip.ms was asked for, kept when the agent goes. voip.ms says an
# order cannot be undone; releasing a number is done by hand on voip.ms.
#
# A spare is one bought ahead for no agent, anywhere in Canada (SPARE_PLACE),
# so a person signing up is given it at once (take_spare) and texted their
# code from it. Taking one orders the next (refill).
#
# The cap is the most numbers the install holds through ordering: an order
# that didn't fail whose number is still on the account (getDIDsInfo), or was
# made in the last day, so a number released by hand stops counting by itself.
#
# Deliberately global: the install's own account pays, and the cap is the
# install's. A row names the agent and the number, nothing the person wrote.
class PhoneNumberOrder < ApplicationRecord
  belongs_to :agent, optional: true

  encrypts_content :number

  enum :state, %w[ ordering ordered failed unknown spare ].index_by(&:itself)

  # Off until switched on, with a cap above 0 and somewhere for calls to go.
  def self.on?
    setting(:order) == true && setting(:order_cap).to_i.positive? &&
      setting(:order_routing).present? && setting(:order_pop).present?
  end

  # Without the request's place, the job waits for the browser's time zone.
  # The starter agent is made at sign-in (User#start_starter), before the
  # person chooses their username; only then is the zone their browser gave
  # saved on their agents (UsernamesController#update, User#take_time_zone).
  ZONE_WAIT = 10.minutes

  def self.later(agent, place, wait: place ? 0 : ZONE_WAIT)
    PhoneNumberOrderJob.set(wait:).perform_later(agent, place&.to_h)
  end

  # A person signing up is asked for their mobile (MobilesController), for a
  # number in its area code. Their agent waits this long for it.
  MOBILE_WAIT = 10.minutes

  # Numbers are ordered in Canada, so a mobile elsewhere (a US one) is given
  # one by the person's time zone.
  def self.near_mobile(agent, number)
    place = Place.from_mobile(number)
    Rails.logger.info("Agent #{agent.id}: a mobile outside Canada; its number is ordered in Canada by the person's time zone") unless place
    later(agent, place || Place.of(agent.user))
  end

  # Without an agent, a spare.
  def self.for(agent, place, voipms: DurableAssistants::Voipms, random: Random.new)
    return unless on?
    return if agent && (agent.phone_number || exists?(agent:)) # tenancy-ok: this agent's own orders; one only, whatever came of it
    return Rails.logger.info("#{label(agent)}: no phone number was ordered; its person has not signed up with a mobile") if agent && !agent.ready_for_number?

    # A place outside Canada (a job queued before numbers were Canadian only)
    # is set aside for the person's time zone; only one they gave: the agent's
    # own may still be the starter's.
    place = nil unless place&.canadian?
    place ||= Place.of(agent&.user)
    number = Search.new(voipms, place, random).number
    return Rails.logger.info("#{label(agent)}: no phone number was ordered; no number was found") unless number

    # Read last, just before buying: what the account holds right now.
    begin
      held = held(voipms)
    rescue DurableAssistants::Voipms::Error => error
      return Rails.logger.warn("#{label(agent)}: no phone number was ordered; could not read the voip.ms account's numbers (#{error.message})")
    end
    if held >= (cap = setting(:order_cap).to_i)
      return Rails.logger.info("#{label(agent)}: no phone number was ordered; the cap of #{cap} numbers held is reached (#{held})")
    end

    # The unique index on an agent's orders decides between two jobs at once:
    # the second's check passed before the first saved, so it buys nothing.
    begin
      order = create!(agent:, number:)
    rescue ActiveRecord::RecordNotUnique
      return Rails.logger.info("#{label(agent)}: no phone number was ordered; it has one already")
    end
    order.buy(voipms)
  end

  def self.setting(key) = DurableAssistants.config(:voipms, key)

  def self.label(agent) = agent ? "Agent #{agent.id}" : "The phone pool"

  SPARE_PLACE = Place.new(country: "CA")

  # One spare kept (PhoneNumberOrderJob): one bought if there is none. A
  # spare whose buy timed out is NotSettled, so the job tries again, settling
  # it once the account lists it: never two buys. A number it didn't order is
  # never taken (phone_pool:adopt).
  def self.refill(voipms = DurableAssistants::Voipms, random: Random.new)
    return unless on?

    unknown.where(agent: nil).each { it.settle(voipms) } # tenancy-ok: the install's spares
    self.for(nil, SPARE_PLACE, voipms:, random:) unless spare.exists? # tenancy-ok: the install's spares
    raise NotSettled, "The phone pool's ordered spare is not on the voip.ms account yet" if unknown.where(agent: nil).exists? # tenancy-ok: the install's spares
  end

  # A spare given to `agent` (Agent::PhonePool#take_spare_number): its
  # number, or nil with none left. One update takes it, matching only a spare
  # still unassigned, so two sign-ups never share one; nil too for an agent
  # whose own order is under way, which the unique index refuses. A savepoint
  # keeps the caller's transaction. One in the province of the person's street
  # address (Place.from_address) comes first, else the oldest.
  def self.take_spare(agent)
    local = Place::AREA_CODES.fetch(Place.from_address(agent.user&.address)&.region, [])
    spare.order(:id).partition { it.number.first(3).in?(local) }.flatten.map(&:id).each do |id| # tenancy-ok: the install's spares
      taken = transaction(requires_new: true) { spare.where(id:).update_all(agent_id: agent.id, state: "ordered", updated_at: Time.current) } # tenancy-ok: the install's spares
      return find(id).number if taken == 1
    end
    nil
  rescue ActiveRecord::RecordNotUnique
    Rails.logger.info("Agent #{agent.id}: takes no spare; it has a number ordered already")
    nil
  end

  # Why `number`, named to adopt as a spare (phone_pool:adopt), can't be:
  # not among `listed`, the account's numbers, or ordered here, or an agent's.
  # nil when it can.
  def self.unadoptable(number, listed)
    if !number.in?(listed) then "not on the voip.ms account"
    elsif all.map(&:number).include?(number) then "already ordered here" # tenancy-ok: the install's orders, across every workspace
    elsif Agent.exists?(phone_number: number) then "an agent's number" # tenancy-ok: a number can belong to only one agent across the install
    end
  end

  # Numbers ordering holds: any order that didn't fail, an unknown one
  # included, whose number the account still has, or that was made within
  # LISTED_WITHIN, as the account may not list it yet. The cap holds money.
  LISTED_WITHIN = 1.day

  # Where voip.ms asks for each text the number gets, so a reply to an
  # approval text reaches the install (TextWebhooksController): its address
  # with its own token, and voip.ms's id for the text, its sender, its number
  # and its words, as voip.ms fills them in. None without a token the
  # callback would admit, or without the install's address.
  def self.sms_callback
    token, app = DurableAssistants::Voipms.setting(:sms_token).to_s, DurableAssistants.config(:app, :url).to_s
    return if token.length < 32 || app.blank?
    URI.join(app, Rails.application.routes.url_helpers.text_webhook_path(token)).to_s + "?id={ID}&from={FROM}&to={TO}&message={MESSAGE}"
  end

  def self.held(voipms)
    numbers = voipms.account_numbers.to_set
    where.not(state: "failed").to_a.count { numbers.include?(it.number) || it.created_at.after?(LISTED_WITHIN.ago) } # tenancy-ok: the install's cap, across every workspace
  end

  def buy(voipms)
    begin
      voipms.order_number(number, routing: self.class.setting(:order_routing), pop: self.class.setting(:order_pop))
    rescue DurableAssistants::Voipms::Error => error
      update!(state: error.reason == :refused ? "failed" : "unknown", detail: error.message)
      # A spare's is settled by its refill trying again.
      PhoneNumberOrderSettleJob.set(wait: SETTLE_WAIT).perform_later(self) if unknown? && agent
      return Rails.logger.warn("#{label}: no phone number was ordered (#{error.message}); " \
        "#{failed? ? "voip.ms refused it" : "check the voip.ms account, which may have it; it is settled from there in #{SETTLE_WAIT.inspect}"}")
    end
    finish(voipms)
  end

  # A buy that timed out may still have bought the number. Settled a minute
  # later by asking voip.ms whether the account lists it (PhoneNumberOrderSettleJob),
  # never by buying again: listed, it is finished as a buy is; not listed,
  # NotSettled, so the job asks again before giving up.
  SETTLE_WAIT = 1.minute

  class NotSettled < StandardError; end

  def settle(voipms = DurableAssistants::Voipms)
    return unless unknown?
    raise NotSettled, "#{label}: its ordered number is not on the voip.ms account yet" unless number.in?(voipms.account_numbers)

    finish(voipms)
  end

  # Never settled: failed, and the person and an admin are told.
  def give_up(error)
    return unless unknown?

    update!(state: "failed", detail: error.message)
    Rails.logger.error("#{label}: its phone number order was never settled (#{error.message})")
    Rails.error.report NotSettled.new("A phone number order was never settled"), handled: true, severity: :error,
      context: { phone_number_order: id, agent: agent_id }
    agent&.workspace&.members&.each do |member|
      Push.deliver member, kind: "error", agent: agent, title: "#{agent.name} has no phone number yet",
        body: "We couldn't finish getting #{agent.name} a phone number. We're looking into it.",
        url: Rails.application.routes.url_helpers.root_path, tag: "phone-number-#{agent.id}"
    end
  end

  private
    def label = self.class.label(agent)

    def finish(voipms)
      update!(state: agent ? "ordered" : "spare")

      begin
        voipms.enable_sms(number, callback: self.class.sms_callback)
      rescue DurableAssistants::Voipms::Error => error
        Rails.logger.warn("#{label}: its ordered number's texts are not on (#{error.message})")
      end
      Rails.logger.warn("#{label}: its ordered number went to another agent") unless agent.nil? || agent.take_ordered_number(number)
    end
end
