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

  # Released: a spare taken out of the pool for good by hand (phone_pool:release), such as a call box's line. Kept,
  # never handed out (take_spare reads only spares); still billed, so it still counts toward the cap (held).
  enum :state, %w[ ordering ordered failed unknown spare released ].index_by(&:itself)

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
    search = Search.new(voipms, place, random)
    number = search.number
    unless number
      return give_up_before_order(agent, search.last_error, reason: "could not search voip.ms for numbers") if search.last_error
      return Rails.logger.info("#{label(agent)}: no phone number was ordered; no number was found")
    end

    # Read last, just before buying: what the account holds right now.
    begin
      held = held(voipms)
    rescue DurableAssistants::Voipms::Error => error
      return give_up_before_order(agent, error, reason: "could not read the voip.ms account's numbers")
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

  def self.give_up_before_order(agent, error, reason:)
    Rails.logger.error("#{label(agent)}: no phone number was ordered; #{reason} (#{error.message})")
    Rails.error.report(error, handled: true, severity: :error, context: { agent: agent&.id })
    notify_no_number(agent)
  end

  def self.notify_no_number(agent)
    agent&.workspace&.members&.each do |member|
      Push.deliver member, kind: "error", agent: agent, title: "#{agent.name} has no phone number yet",
        body: "We couldn't finish getting #{agent.name} a phone number. We're looking into it.",
        url: Rails.application.routes.url_helpers.root_path, tag: "phone-number-#{agent.id}"
    end
  end

  SPARE_PLACE = Place.new(country: "CA")

  # One spare kept (PhoneNumberOrderJob): one bought if there is none. A
  # spare whose buy timed out is NotSettled, so the job tries again, settling
  # it once the account lists it: never two buys. A number it didn't order is
  # never taken (phone_pool:adopt).
  def self.refill(voipms = DurableAssistants::Voipms, random: Random.new)
    return unless on?

    unknown.where(agent: nil).each { it.settle(voipms) } # tenancy-ok: the install's spares
    set_aside_in_use
    self.for(nil, SPARE_PLACE, voipms:, random:) unless spare.exists? # tenancy-ok: the install's spares
    raise NotSettled, "The phone pool's ordered spare is not on the voip.ms account yet" if unknown.where(agent: nil).exists? # tenancy-ok: the install's spares
  end

  # A spare given to `agent` (Agent::PhonePool#take_spare_number): its
  # number, or nil with none left. One update takes it, matching only a spare
  # still unassigned, so two sign-ups never share one; nil too for an agent
  # whose own order is under way, which the unique index refuses. A savepoint
  # keeps the caller's transaction. One with the area code of the person's
  # cell comes first, then one in its province (Place.from_mobile), else the oldest.
  def self.take_spare(agent)
    set_aside_in_use
    cell = Place.from_mobile(ApprovalPhone.where(user_id: agent.user_id).pick(:number)) # tenancy-ok: the agent's own person's cell
    province = Place::AREA_CODES.fetch(cell&.region, [])
    nearness = ->(number) { if number.first(3) == cell&.area_code then 0 elsif province.include?(number.first(3)) then 1 else 2 end }
    spare.order(:id).pluck(:id, :number).group_by { nearness.(it.last) }.sort.flat_map { it.last.map(&:first) }.each do |id| # tenancy-ok: the install's spares
      taken = transaction(requires_new: true) do
        spare.where(id:).update_all(agent_id: agent.id, state: "ordered", updated_at: Time.current) == 1 && find(id).tap { it.hand_stops_to(agent) } # tenancy-ok: the install's spares
      end
      return taken.number if taken
    end
    nil
  rescue ActiveRecord::RecordNotUnique
    Rails.logger.info("Agent #{agent.id}: takes no spare; it has a number ordered already")
    nil
  end

  # A spare an admin gave an agent by hand (Agent#take_number_by_hand) is
  # spare no more, so take_spare never gives it out again; still held, it
  # still counts against the cap. Its STOP list goes to the agent.
  def self.taken_by_hand(number, agent)
    transaction { spare_with(number)&.tap { it.update!(state: "ordered") }&.hand_stops_to(agent) }
  end

  # A spare some agent has is no spare, however they got it: it is offered to no one, who texted it STOP is theirs to keep,
  # and it is a spare again when they go (let_go). Its row stays.
  def self.set_aside_in_use
    spare.select(&:in_use?).each do |row| # tenancy-ok: the install's spares
      transaction do
        agent = Agent.lock.find_by(phone_number: row.number) or next # tenancy-ok: a number belongs to one agent install-wide
        spare.where(id: row.id).update_all(state: "ordered", updated_at: Time.current) # tenancy-ok: the install's spares
        agent.update_column(:texts_stopped, agent.texts_stopped | take_stops(row.number))
      end
    end
  end

  # The spare with `number`. Numbers are sealed, so they are read, not queried.
  def self.spare_with(number) = spare.find { it.number == number } # tenancy-ok: the install's spares

  # Who texted STOP to this number while it was a spare, or before, while an
  # agent who has gone had it (Agent#texts_stopped?). The agent who takes it
  # next takes the list (hand_stops_to), so only one record ever holds it.
  def texts_stopped?(recipient) = texts_stopped.include?(recipient)
  def stop_texts(recipient) = with_lock { !texts_stopped?(recipient) && update!(texts_stopped: texts_stopped + [ recipient ]) }
  def start_texts(recipient) = with_lock { texts_stopped?(recipient) && update!(texts_stopped: texts_stopped - [ recipient ]) }

  def hand_stops_to(agent)
    with_lock do
      agent.update!(texts_stopped: agent.texts_stopped | texts_stopped)
      update!(texts_stopped: [])
    end
  end

  # Who texted STOP to a number is the number's to keep: whoever has it next, however they get it, texts them nothing.
  # A number never ordered here, typed into an agent's settings, has no row until she goes and somebody stopped it; the
  # one made then is released, so it is given to no one, and is no order, so it is no part of the cap (held).
  KEPT_FOR_STOPS = "never ordered here; kept for who texted it STOP"
  def kept_for_stops? = released? && detail == KEPT_FOR_STOPS

  # A number's rows, whatever became of their link to an agent. Numbers are sealed, so read.
  def self.holding(number) = number ? where.not(state: "failed").order(:id).select { it.number == number } : [] # tenancy-ok: a number is one across the install

  def self.keep_stops(number, stops)
    return if number.nil? || stops.empty?
    row = holding(number).first || create!(number:, state: "released", detail: KEPT_FOR_STOPS)
    row.with_lock { row.update!(texts_stopped: row.texts_stopped | stops) }
  end

  def self.take_stops(number)
    holding(number).flat_map { |row| row.with_lock { row.texts_stopped.tap { row.update!(texts_stopped: []) if it.any? } } }.uniq
  end

  # Whether an agent has its number now, another than the one `leaving`.
  def in_use?(leaving: nil) = Agent.where.not(id: leaving).exists?(phone_number: number) # tenancy-ok: a number belongs to one agent install-wide

  # `agent` is going: her orders, one found by her number too where its link is lost, are spares again. Each, and her own
  # number, keeps who texted her STOP, as she may have changed numbers since. Not one another agent has now: it stays that
  # agent's, and so does its list.
  def self.let_go(agent)
    orders, stops = ordered.where(agent:) | holding(agent.phone_number).select(&:ordered?), agent.stops_now
    free = orders.reject { it.in_use?(leaving: agent) }
    [ agent.phone_number, *free.map(&:number) ].uniq.each { keep_stops(it, stops) }
    free.each { it.update!(agent_id: nil, state: "spare") }
  end

  # An agent is given another number, or none: the one it had is a spare again where its order names no one. An order of
  # its own stays its own until it goes (let_go), so it is never given a second.
  def self.back_to_pool(number) = holding(number).select { it.ordered? && it.agent_id.nil? }.each { it.update!(state: "spare") }

  # Why `number`, named to adopt as a spare (phone_pool:adopt), can't be:
  # not among `listed`, the account's numbers, or ordered here, or an agent's.
  # nil when it can.
  def self.unadoptable(number, listed)
    if !number.in?(listed) then "not on the voip.ms account"
    elsif all.reject(&:kept_for_stops?).map(&:number).include?(number) then "already ordered here" # tenancy-ok: the install's orders, across every workspace
    elsif Agent.exists?(phone_number: number) then "an agent's number" # tenancy-ok: a number can belong to only one agent across the install
    end
  end

  # Why `number`, named to release (phone_pool:release), can't be: an agent's,
  # as an order's or as its own number, or no spare here. nil when it can.
  def self.unreleasable(number)
    if Agent.exists?(phone_number: number) || all.any? { it.agent_id && it.number == number } then "an agent's number" # tenancy-ok: a number belongs to one agent install-wide; the install's orders
    elsif !spare_with(number) then "not a spare here"
    end
  end

  # Takes the spares with `numbers` out of the pool for good, each row kept with
  # `detail` (who, when, why), all in one transaction: one no longer spare by
  # then undoes the rest, loudly.
  def self.release(numbers, detail:)
    transaction do
      numbers.each do |number|
        id = spare_with(number)&.id
        next if id && spare.where(id:).update_all(state: "released", detail:, updated_at: Time.current) == 1 # tenancy-ok: the install's spares
        raise ArgumentError, "#{number} is no longer a spare; nothing was released"
      end
    end
  end

  # Numbers ordering holds: any order that didn't fail, an unknown or released
  # one included, whose number the account still has, or that was made within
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
    where.not(state: "failed").reject(&:kept_for_stops?).count { numbers.include?(it.number) || it.created_at.after?(LISTED_WITHIN.ago) } # tenancy-ok: the install's cap, across every workspace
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
    finish(voipms, schedule_settle: true)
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

  # Never settled: failed unless already held without SMS (stays unknown so held() counts it), and the person and an admin are told.
  def give_up(error)
    return unless unknown?

    update!(state: error.is_a?(NotSettled) ? "failed" : "unknown", detail: error.message)
    Rails.logger.error("#{label}: its phone number order was never settled (#{error.message})")
    Rails.error.report NotSettled.new("A phone number order was never settled"), handled: true, severity: :error,
      context: { phone_number_order: id, agent: agent_id }
    self.class.notify_no_number(agent)
  end

  private
    def label = self.class.label(agent)

    def finish(voipms, schedule_settle: false)
      begin
        voipms.enable_sms(number, callback: self.class.sms_callback)
      rescue DurableAssistants::Voipms::Error => error
        update!(state: "unknown", detail: error.message)
        Rails.logger.error("#{label}: its ordered number's texts are not on (#{error.message})")
        Rails.error.report(error, handled: true, severity: :error, context: { phone_number_order: id, agent: agent_id })
        PhoneNumberOrderSettleJob.set(wait: SETTLE_WAIT).perform_later(self) if schedule_settle && agent
        raise
      end

      update!(state: agent ? "ordered" : "spare", detail: nil)
      Rails.logger.warn("#{label}: its ordered number went to another agent") unless agent.nil? || agent.take_ordered_number(number)
    end
end
